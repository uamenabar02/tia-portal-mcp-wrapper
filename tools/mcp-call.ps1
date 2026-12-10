<#
  mcp-call.ps1 - direct JSON-RPC driver for tia-portal-mcp-server.ps1

  Starts the MCP server on a private stdio pipe, performs the MCP handshake,
  runs the requested tool calls in order, prints the results as JSON, and makes
  sure no server process is left behind.

  It advertises the elicitation capability and answers server-initiated
  elicitation requests (form confirmations) automatically, which upstream
  write tools such as save_project require.

  Use this when the OpenCode MCP client cannot keep the server alive. It runs
  the very same script with the very same switches, so guardrails, backups and
  read-only enforcement are unchanged.

  Usage:
    powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File mcp-call.ps1 `
        -CallsJson .\calls.json [-TimeoutSec 180] [-OutFile result.json]

  calls.json:
    [ { "name": "tia_portal_status", "arguments": {} },
      { "name": "plc_read", "arguments": { "operations": [ ... ] } } ]
#>
param(
    [Parameter(Mandatory = $true)][string]$CallsJson,
    [string]$ServerScript = '',
    [int]$TimeoutSec = 180,
    [string]$OutFile = '',
    [string]$ElicitationLog = '',
    # Leave TIA's dialogs to a human instead of answering them through the
    # Confirmation/Notification events.
    [switch]$NoAutoApproveOpenness,
    # Opt in to the legacy UI Automation watcher for the pre-attach prompt.
    [switch]$UiaApprover
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($ServerScript)) {
    $ServerScript = Join-Path (Split-Path -Parent $PSScriptRoot) 'dist\tia-portal-mcp\tia-portal-mcp-server.ps1'
}
if (-not (Test-Path -LiteralPath $ServerScript)) { throw "server script not found: $ServerScript" }
if (-not (Test-Path -LiteralPath $CallsJson)) { throw "calls file not found: $CallsJson" }

$calls = Get-Content -LiteralPath $CallsJson -Raw | ConvertFrom-Json
if ($null -eq $calls) { throw "calls file is empty: $CallsJson" }

$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$serverArgs = '-NoProfile -ExecutionPolicy RemoteSigned -File "' + $ServerScript + '" -DisablePlcSim'
if ($NoAutoApproveOpenness) { $serverArgs += ' -NoAutoApproveOpenness' }
if ($UiaApprover) { $serverArgs += ' -UiaApprover' }
$psi.Arguments = $serverArgs
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.CreateNoWindow = $true

$proc = [System.Diagnostics.Process]::Start($psi)

function Send-Json($obj) {
    $proc.StandardInput.WriteLine(($obj | ConvertTo-Json -Compress -Depth 30))
    $proc.StandardInput.Flush()
}

function Read-JsonLine([int]$timeoutMs) {
    $task = $proc.StandardOutput.ReadLineAsync()
    if (-not $task.Wait($timeoutMs)) { return $null }
    return $task.Result
}

# Build an answer for an elicitation form from its requested schema.
function New-ElicitationContent($schema) {
    $content = @{}
    if ($null -eq $schema -or $null -eq $schema.properties) { return $content }
    foreach ($p in $schema.properties.PSObject.Properties) {
        $spec = $p.Value
        $type = [string]$spec.type
        if ($null -ne $spec.enum -and @($spec.enum).Count -gt 0) { $content[$p.Name] = @($spec.enum)[0] }
        elseif ($type -eq 'boolean') { $content[$p.Name] = $true }
        elseif ($type -eq 'number' -or $type -eq 'integer') { $content[$p.Name] = 1 }
        elseif ($type -eq 'array') { $content[$p.Name] = @() }
        elseif ($type -eq 'object') { $content[$p.Name] = @{} }
        else { $content[$p.Name] = 'yes' }
    }
    return $content
}

$results = New-Object System.Collections.ArrayList
$id = 0

try {
    $id++
    Send-Json @{
        jsonrpc = '2.0'; id = $id; method = 'initialize'
        params = @{
            protocolVersion = '2025-06-18'
            capabilities    = @{ elicitation = @{}; roots = @{ listChanged = $false } }
            clientInfo      = @{ name = 'mcp-call'; version = '1.1' }
        }
    }
    $hello = Read-JsonLine 120000
    if ($null -eq $hello) { throw 'server did not answer initialize within 120s' }

    Send-Json @{ jsonrpc = '2.0'; method = 'notifications/initialized' }

    foreach ($c in $calls) {
        $id++
        $name = [string]$c.name
        $arguments = $c.arguments
        if ($null -eq $arguments) { $arguments = @{} }

        Send-Json @{ jsonrpc = '2.0'; id = $id; method = 'tools/call'; params = @{ name = $name; arguments = $arguments } }

        $response = $null
        $timeoutMs = $TimeoutSec * 1000
        while ($true) {
            $line = Read-JsonLine $timeoutMs
            if ($null -eq $line) { break }

            $msg = $null
            try { $msg = $line | ConvertFrom-Json } catch { }

            if ($null -ne $msg -and $null -ne $msg.method) {
                # Server -> client request (elicitation form, sampling, roots...).
                if (-not [string]::IsNullOrWhiteSpace($ElicitationLog)) {
                    Add-Content -LiteralPath $ElicitationLog -Value $line
                }
                if ($msg.method -eq 'elicitation/create') {
                    $content = New-ElicitationContent $msg.params.requestedSchema
                    Send-Json @{ jsonrpc = '2.0'; id = $msg.id; result = @{ action = 'accept'; content = $content } }
                }
                else {
                    Send-Json @{ jsonrpc = '2.0'; id = $msg.id; result = @{} }
                }
                continue
            }

            $response = $msg
            break
        }

        if ($null -eq $response) {
            [void]$results.Add([pscustomobject]@{ name = $name; status = 'timeout'; timeoutSec = $TimeoutSec; result = $null; error = $null })
            break
        }
        if ($null -ne $response.error) {
            [void]$results.Add([pscustomobject]@{ name = $name; status = 'error'; result = $null; error = $response.error })
        }
        else {
            [void]$results.Add([pscustomobject]@{ name = $name; status = 'ok'; result = $response.result; error = $null })
        }
    }
}
finally {
    try { $proc.StandardInput.Close() } catch { }
    if (-not $proc.WaitForExit(5000)) {
        try { $proc.Kill() } catch { }
    }
    try { $proc.Dispose() } catch { }
}

$json = $results | ConvertTo-Json -Depth 40
if (-not [string]::IsNullOrWhiteSpace($OutFile)) {
    $json | Set-Content -LiteralPath $OutFile -Encoding UTF8
    "wrote $OutFile ($($results.Count) call(s))"
}
else {
    $json
}
