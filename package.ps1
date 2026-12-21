# Rebuilds the portable package from the repo and verifies it end to end.
#
#   powershell -NoProfile -ExecutionPolicy RemoteSigned -File package.ps1
#
# Steps: sync the tracked sources into dist\, rebuild the zip, extract to a
# temporary folder, run verify.ps1 against the EXTRACTED server, and report.
# The zip is deliberately gitignored; this script is the supported way to
# regenerate it (also after the environment wipes untracked files).
[CmdletBinding()]
param(
    [string]$Version = '1.3.0',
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
$skillsSrc = Join-Path $root 'skills\tia-portal-engineering'
if (Test-Path -LiteralPath $skillsSrc) {
    $skillsDst = Join-Path $packageDir 'skills\tia-portal-engineering'
    if (Test-Path -LiteralPath $skillsDst) { Remove-Item -LiteralPath $skillsDst -Recurse -Force }
    Copy-Item -LiteralPath $skillsSrc -Destination $skillsDst -Recurse -Force
    Ok "synced skill tia-portal-engineering"
}

# 2. Rebuild the zip from a clean staging copy. The package folder accumulates
# machine-local state (backups/, change_log/, _ref/, project-specific exports);
# none of that may ever ship. Also replace the live allowed_projects.json with
# the empty example so no local project paths leak into the archive.
Add-Type -AssemblyName System.IO.Compression.FileSystem
if (Test-Path -LiteralPath $zipPath) { Remove-Item -LiteralPath $zipPath -Force }
$stage = Join-Path $env:TEMP ("tia-mcp-stage-" + [guid]::NewGuid().ToString('N'))
try {
    New-Item -ItemType Directory -Path $stage -Force | Out-Null
    $excludeDirs = @('backups', 'change_log', '_ref', 'hmi_scripts')
    foreach ($item in @(Get-ChildItem -LiteralPath $packageDir -Force)) {
        if ($item.PSIsContainer -and ($excludeDirs -contains $item.Name)) { continue }
        if (-not $item.PSIsContainer -and ($item.Name -like 'fb9996_*.xml' -or $item.Name -eq 'wt_template.xml' -or $item.Name -eq 'project-secrets.json' -or $item.Name -like '*.zip')) { continue }
        Copy-Item -LiteralPath $item.FullName -Destination $stage -Recurse -Force
    }
    $stageExample = Join-Path $stage 'allowed_projects.example.json'
    if (Test-Path -LiteralPath $stageExample) {
        Copy-Item -LiteralPath $stageExample -Destination (Join-Path $stage 'allowed_projects.json') -Force
        Ok "staged allowed_projects.json replaced with the empty example"
    }
    [System.IO.Compression.ZipFile]::CreateFromDirectory($stage, $zipPath, [System.IO.Compression.CompressionLevel]::Optimal, $false)
} finally {
    try {
        $stageFull = (Get-Item -LiteralPath $stage -ErrorAction Stop).FullName
        Remove-Item -LiteralPath $stageFull -Recurse -Force -ErrorAction Stop
    } catch { Write-Host ("  WARN cleanup of staging folder failed: " + $_.Exception.Message) }
}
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
    & powershell.exe -NoProfile -ExecutionPolicy RemoteSigned -File $verify -ServerPath $extractedServer -LogDir (Join-Path $tmp 'verify-logs') 2>&1 | ForEach-Object { Write-Host ("  " + $_) }
    if ($LASTEXITCODE -ne 0) { Fail "verify.ps1 failed with exit code $LASTEXITCODE" }
    Ok 'extract -> verify round trip'
} finally {
    try { Remove-Item -LiteralPath $tmp -Recurse -Force } catch { }
}
Write-Host '=== package ready ==='
Write-Host $zipPath
