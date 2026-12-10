#Requires -Version 5.1
<#
    Builds a single-file installer with IExpress (built into Windows, no compiler).

    The result extracts the package to a temp folder and runs install.cmd, so the
    behaviour is identical to double-clicking install.cmd in the zip.

    IExpress flattens directories, so only files at the package root are bundled;
    the vendor nupkg is copied to the root for the build.
#>
[CmdletBinding()]
param(
    [string]$PackageDir = "",
    [string]$OutputPath = "",
    [switch]$KeepBuildFiles
)

$ErrorActionPreference = 'Stop'

# $PSScriptRoot is not populated inside param() defaults when run with -File.
if ([string]::IsNullOrWhiteSpace($PackageDir)) { $PackageDir = $PSScriptRoot }
if ([string]::IsNullOrWhiteSpace($OutputPath)) { $OutputPath = Join-Path $PackageDir 'Install-TiaPortalMcp.exe' }

$iexpress = Join-Path $env:WINDIR 'System32\iexpress.exe'
if (-not (Test-Path -LiteralPath $iexpress)) {
    throw "IExpress not found at $iexpress (it is part of Windows; some images remove it)."
}

# ---- stage a flat copy ------------------------------------------------------
$stage = Join-Path $env:TEMP ('tiamcp-exe-' + [guid]::NewGuid().ToString('N').Substring(0, 8))
New-Item -ItemType Directory -Path $stage -Force | Out-Null

$rootFiles = @(
    'install.cmd',
    'install.ps1',
    'tia-portal-mcp-server.ps1',
    'verify.ps1',
    'uninstall.ps1',
    'README.md',
    'allowed_projects.json',
    'VERSION.txt'
)
foreach ($f in $rootFiles) {
    $src = Join-Path $PackageDir $f
    if (-not (Test-Path -LiteralPath $src)) { throw "missing package file: $f" }
    Copy-Item -LiteralPath $src -Destination (Join-Path $stage $f) -Force
}

$nupkg = Get-ChildItem -LiteralPath (Join-Path $PackageDir 'vendor') -Filter 'tiamcpserver*.nupkg' -ErrorAction SilentlyContinue |
    Select-Object -First 1
if (-not $nupkg) { throw "vendor nupkg not found under $PackageDir\vendor" }
Copy-Item -LiteralPath $nupkg.FullName -Destination (Join-Path $stage $nupkg.Name) -Force

$files = @(Get-ChildItem -LiteralPath $stage -File | Sort-Object Name)
Write-Host "Staged $($files.Count) files in $stage" -ForegroundColor Cyan

# ---- build the SED ----------------------------------------------------------
$sb = New-Object System.Text.StringBuilder
[void]$sb.AppendLine('[Version]')
[void]$sb.AppendLine('Class=IEXPRESS')
[void]$sb.AppendLine('SEDVersion=3')
[void]$sb.AppendLine('[Options]')
[void]$sb.AppendLine('PackagePurpose=InstallApp')
[void]$sb.AppendLine('ShowInstallProgramWindow=1')
[void]$sb.AppendLine('HideExtractAnimation=1')
[void]$sb.AppendLine('UseLongFileName=1')
[void]$sb.AppendLine('InsideCompressed=0')
[void]$sb.AppendLine('CAB_FixedSize=0')
[void]$sb.AppendLine('CAB_ResvCodeSigning=0')
[void]$sb.AppendLine('RebootMode=N')
[void]$sb.AppendLine('InstallPrompt=')
[void]$sb.AppendLine('DisplayLicense=')
[void]$sb.AppendLine('FinishMessage=')
[void]$sb.AppendLine("TargetName=$OutputPath")
[void]$sb.AppendLine('FriendlyName=TIA Portal MCP Server')
[void]$sb.AppendLine('AppLaunched=install.cmd')
[void]$sb.AppendLine('PostInstallCmd=<None>')
[void]$sb.AppendLine('AdminQuietInstCmd=')
[void]$sb.AppendLine('UserQuietInstCmd=')
[void]$sb.AppendLine('SourceFiles=SourceFiles')
[void]$sb.AppendLine('[Strings]')
for ($i = 0; $i -lt $files.Count; $i++) {
    [void]$sb.AppendLine(('FILE{0}="{1}"' -f $i, $files[$i].Name))
}
[void]$sb.AppendLine('[SourceFiles]')
[void]$sb.AppendLine("SourceFiles0=$stage\")
[void]$sb.AppendLine('[SourceFiles0]')
for ($i = 0; $i -lt $files.Count; $i++) {
    [void]$sb.AppendLine(('%FILE{0}%=' -f $i))
}

$sed = Join-Path $stage 'build.sed'
# IExpress expects ANSI/UTF-8 without BOM; plain ASCII content here
[System.IO.File]::WriteAllText($sed, $sb.ToString(), (New-Object System.Text.UTF8Encoding($false)))

# ---- run IExpress -----------------------------------------------------------
if (Test-Path -LiteralPath $OutputPath) { Remove-Item -LiteralPath $OutputPath -Force }
Write-Host 'Running IExpress ...' -ForegroundColor Cyan
$proc = Start-Process -FilePath $iexpress -ArgumentList @('/N', '/Q', $sed) -Wait -PassThru -NoNewWindow
if ($proc.ExitCode -ne 0) { throw "IExpress failed with exit code $($proc.ExitCode)" }
if (-not (Test-Path -LiteralPath $OutputPath)) { throw "IExpress reported success but $OutputPath does not exist" }

$info = Get-Item -LiteralPath $OutputPath
Write-Host ''
Write-Host ("Built: {0} ({1} KB)" -f $info.FullName, [math]::Round($info.Length / 1KB, 1)) -ForegroundColor Green
Write-Host 'Double-click it to install, or run it with installer arguments, e.g.:' -ForegroundColor DarkGray
Write-Host ('  "{0}" -ProjectPath "D:\Tia\MyProject.ap21"' -f $info.FullName) -ForegroundColor DarkGray

if (-not $KeepBuildFiles) {
    try { Remove-Item -LiteralPath $stage -Recurse -Force -ErrorAction Stop }
    catch { Write-Host "Could not delete staging folder: $stage" -ForegroundColor DarkGray }
}
