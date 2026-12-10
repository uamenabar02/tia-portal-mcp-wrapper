# Rebuilds the portable 1.2.0 package from the repo and verifies it end to end.
#
#   powershell -NoProfile -ExecutionPolicy Bypass -File package.ps1
#
# Steps: sync the tracked sources into dist\, rebuild the zip, extract to a
# temporary folder, run verify.ps1 against the EXTRACTED server, and report.
# The zip is deliberately gitignored; this script is the supported way to
# regenerate it (also after the environment wipes untracked files).
[CmdletBinding()]
param(
    [string]$Version = '1.2.0',
    [switch]$SkipVerify
)

$ErrorActionPreference = 'Stop'
$root = $PSScriptRoot
$packageDir = Join-Path $root 'dist\tia-portal-mcp'
$zipPath = Join-Path $root ("dist\tia-portal-mcp-$Version.zip")
$server = Join-Path $root 'tia-portal-mcp-server.ps1'
$helper = Join-Path $root 'set-project-password.ps1'

function Fail([string]$m) { throw $m }
function Ok([string]$m) { Write-Host ("  OK   " + $m) }

Write-Host "=== packaging $Version ==="

foreach ($f in @($server, $helper, (Join-Path $packageDir 'verify.ps1'))) {
    if (-not (Test-Path -LiteralPath $f)) { Fail ("missing required file: $f") }
}

# 1. Sync sources into the package folder.
Copy-Item -LiteralPath $server -Destination (Join-Path $packageDir 'tia-portal-mcp-server.ps1') -Force
Copy-Item -LiteralPath $helper -Destination (Join-Path $packageDir 'set-project-password.ps1') -Force
Ok "synced server ($((Get-Item $server).Length) bytes) and password helper"

# 2. Rebuild the zip.
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
[System.IO.Compression.ZipFile]::CreateFromDirectory($packageDir, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
$zip = [System.IO.Compression.ZipFile]::OpenRead($zipPath)
$count = $zip.Entries.Count
$zip.Dispose()
Ok ("rebuilt " + (Split-Path -Leaf $zipPath) + " ($count entries, $((Get-Item $zipPath).Length) bytes)")

if ($SkipVerify) { Write-Host '=== done (verify skipped) ==='; exit 0 }

# 3. Extract and verify the EXTRACTED copy (not the repo copy).
$tmp = Join-Path $env:TEMP ("tia-mcp-verify-" + [guid]::NewGuid().ToString('N'))
try {
    [System.IO.Compression.ZipFile]::ExtractToDirectory($zipPath, $tmp)
    $verify = Join-Path $tmp 'verify.ps1'
    $extractedServer = Join-Path $tmp 'tia-portal-mcp-server.ps1'
    if (-not (Test-Path -LiteralPath $verify)) { Fail 'zip is missing verify.ps1' }
    Write-Host '=== verifying extracted package ==='
    & powershell.exe -NoProfile -ExecutionPolicy Bypass -File $verify -ServerPath $extractedServer 2>&1 | ForEach-Object { Write-Host ("  " + $_) }
    if ($LASTEXITCODE -ne 0) { Fail "verify.ps1 failed with exit code $LASTEXITCODE" }
    Ok 'extract -> verify round trip'
} finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch { }
}
Write-Host '=== package ready ==='
Write-Host $zipPath
