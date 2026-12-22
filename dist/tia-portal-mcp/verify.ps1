#Requires -Version 5.1
<#
    Self-test for the TIA Portal MCP server: starts it, performs the MCP handshake,
    lists the tools and reports protocol problems. Exit code 0 = healthy.
#>
[CmdletBinding()]
param(
    [string]$ServerPath = "",
    [int]$TimeoutSeconds = 90,
    # Alternate log dir (own single-instance lock namespace) so the self-test can
    # run while another server instance is live on this machine.
    [string]$LogDir = ""
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not populated inside param() defaults when run with -File.
if ([string]::IsNullOrWhiteSpace($ServerPath)) { $ServerPath = Join-Path $PSScriptRoot 'tia-portal-mcp-server.ps1' }

if (-not (Test-Path -LiteralPath $ServerPath)) {
    Write-Host "FAIL  server script not found: $ServerPath" -ForegroundColor Red
    exit 1
}

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$psi.Arguments = '-NoProfile -ExecutionPolicy RemoteSigned -File "' + $ServerPath + '"'
if (-not [string]::IsNullOrWhiteSpace($LogDir)) { $psi.Arguments += ' -LogDir "' + $LogDir + '"' }
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$psi.WorkingDirectory = Split-Path -Parent $ServerPath

$p = New-Object System.Diagnostics.Process
$p.StartInfo = $psi
$null = $p.Start()
$errTask = $p.StandardError.ReadToEndAsync()

function Send-Json($obj) {
    $p.StandardInput.WriteLine(($obj | ConvertTo-Json -Depth 20 -Compress))
    $p.StandardInput.Flush()
}

function Read-Until($expectId, $deadlineMs) {
    $seen = @()
    while ($true) {
        $remaining = $deadlineMs - [Environment]::TickCount
        if ($remaining -le 0) { return @{ msg = $null; seen = $seen } }
        $task = $p.StandardOutput.ReadLineAsync()
        if (-not $task.Wait($remaining)) { return @{ msg = $null; seen = $seen } }
        $line = $task.Result
        if ($null -eq $line) { return @{ msg = $null; seen = $seen } }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        $seen += $line
        try { $msg = $line | ConvertFrom-Json } catch { continue }
        if ($null -ne $msg.id -and $msg.id -eq $expectId) { return @{ msg = $msg; seen = $seen } }
    }
}

$deadline = [Environment]::TickCount + ($TimeoutSeconds * 1000)
$failed = $false

try {
    Write-Host "Testing: $ServerPath" -ForegroundColor Cyan

    Send-Json @{ jsonrpc = '2.0'; id = 1; method = 'initialize'; params = @{
            protocolVersion = '2024-11-05'
            capabilities    = @{}
            clientInfo      = @{ name = 'verify'; version = '1.0' } } }
    $r1 = Read-Until 1 $deadline
    if (-not $r1.msg) {
        Write-Host 'FAIL  no answer to initialize (server did not start)' -ForegroundColor Red
        $failed = $true
    } else {
        Write-Host ("OK    initialize -> {0} {1}" -f $r1.msg.result.serverInfo.name, $r1.msg.result.serverInfo.version) -ForegroundColor Green
    }

    if (-not $failed) {
        Send-Json @{ jsonrpc = '2.0'; method = 'notifications/initialized' }
        Start-Sleep -Milliseconds 300

        Send-Json @{ jsonrpc = '2.0'; id = 2; method = 'tools/list'; params = @{} }
        $r2 = Read-Until 2 $deadline
        if (-not $r2.msg) {
            Write-Host 'FAIL  no answer to tools/list' -ForegroundColor Red
            $failed = $true
        } else {
            $tools = @($r2.msg.result.tools)
            $native = @($tools | Where-Object { $_.name -like 'tia_portal_*' })
            $upstream = $tools.Count - $native.Count
            Write-Host ("OK    tools/list -> {0} tools ({1} native, {2} upstream)" -f $tools.Count, $native.Count, $upstream) -ForegroundColor Green
            if ($upstream -eq 0) {
                Write-Host 'WARN  no upstream tools: install with dotnet tool install --global TiaMcpServer --version 4.3.0' -ForegroundColor Yellow
            }
            if (-not ($tools | Where-Object { $_.name -eq 'tia_portal_plc_sim' })) {
                Write-Host 'WARN  tia_portal_plc_sim is missing' -ForegroundColor Yellow
            }
        }

        # protocol hygiene: no response may carry a null id, error codes must be numbers
        $bad = 0
        foreach ($line in (@($r1.seen) + @($r2.seen))) {
            try { $m = $line | ConvertFrom-Json } catch { Write-Host "FAIL  non-JSON on stdout: $($line.Substring(0, [Math]::Min(100, $line.Length)))" -ForegroundColor Red; $bad++; continue }
            if ($null -eq $m.id -and [string]::IsNullOrEmpty($m.method)) { Write-Host 'FAIL  response with null id' -ForegroundColor Red; $bad++ }
            if ($null -ne $m.id -and $m.error -and ($m.error.code -isnot [int])) { Write-Host 'FAIL  non-numeric error code' -ForegroundColor Red; $bad++ }
        }
        if ($bad -eq 0) { Write-Host 'OK    protocol hygiene' -ForegroundColor Green } else { $failed = $true }
    }
}
finally {
    try { $p.StandardInput.Close() } catch { }
    Start-Sleep -Milliseconds 400
    if (-not $p.HasExited) { try { $p.Kill() } catch { } }
    $err = ''
    try { $err = $errTask.Result } catch { }
    if ($err) {
        $interesting = @($err -split "`r?`n" | Where-Object { $_ -match 'not found|failed|error|Openness|bundled|upstream tools merged' })
        if ($interesting.Count -gt 0) {
            Write-Host 'Server diagnostics:' -ForegroundColor DarkGray
            $interesting | Select-Object -First 10 | ForEach-Object { Write-Host "  $_" -ForegroundColor DarkGray }
        }
    }
}

if ($failed) { Write-Host 'RESULT: FAILED' -ForegroundColor Red; exit 1 }
Write-Host 'RESULT: healthy' -ForegroundColor Green
exit 0
