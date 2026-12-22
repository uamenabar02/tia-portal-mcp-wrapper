#Requires -Version 5.1
<#
    Installs the TIA Portal MCP server on this machine and registers it with Claude Code.

    Examples
      powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1
      powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -ProjectPath "D:\Tia\Demo\Demo.ap21"
      powershell -NoProfile -ExecutionPolicy Bypass -File install.ps1 -InstallDir "C:\Tools\TiaPortalMcp" -WorkspaceRoot "D:\Tia"
#>
[CmdletBinding()]
param(
    [string]$ProjectPath = "",
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp'),
    [string]$WorkspaceRoot = "",
    [ValidateSet('read-only', 'read-write')][string]$AccessMode = 'read-write',
    [string]$DocsRoot = "",
    [ValidateSet('user', 'project', 'local')][string]$Scope = 'user',
    [switch]$NoRegister,
    [switch]$SkipVerify,
    # Also install the tia-portal-engineering agent skill (SKILL.md + references)
    # into the skills directory OpenCode reads (~\.agents\skills by default).
    [switch]$InstallSkill,
    [string]$SkillInstallDir = ""
)

$ErrorActionPreference = 'Stop'
$serverName = 'tia-portal'
$pkgVersion = '4.3.0'

function Write-Step($text) { Write-Host "`n== $text" -ForegroundColor Cyan }
function Write-Ok($text) { Write-Host "   OK   $text" -ForegroundColor Green }
function Write-Warn2($text) { Write-Host "   WARN $text" -ForegroundColor Yellow }
function Write-Bad($text) { Write-Host "   FAIL $text" -ForegroundColor Red }

function Test-Bitdefender {
    foreach ($p in @("$env:ProgramFiles\Bitdefender", "${env:ProgramFiles(x86)}\Bitdefender")) {
        if ($p -and (Test-Path -LiteralPath $p)) { return $true }
    }
    return $false
}

function Find-OpennessApiDir {
    if ($env:TIA_OPENNESS_API_DIR -and (Test-Path -LiteralPath $env:TIA_OPENNESS_API_DIR)) { return $env:TIA_OPENNESS_API_DIR }
    $roots = @()
    if ($env:ProgramFiles) { $roots += (Join-Path $env:ProgramFiles 'Siemens\Automation') }
    if (${env:ProgramFiles(x86)}) { $roots += (Join-Path ${env:ProgramFiles(x86)} 'Siemens\Automation') }
    $found = @()
    foreach ($r in $roots) {
        if (-not (Test-Path -LiteralPath $r)) { continue }
        foreach ($portal in @(Get-ChildItem -LiteralPath $r -Directory -Filter 'Portal V*' -ErrorAction SilentlyContinue)) {
            $pub = Join-Path $portal.FullName 'PublicAPI'
            if (-not (Test-Path -LiteralPath $pub)) { continue }
            foreach ($ver in @(Get-ChildItem -LiteralPath $pub -Directory -ErrorAction SilentlyContinue)) {
                $net = Join-Path $ver.FullName 'net48'
                if (Test-Path -LiteralPath (Join-Path $net 'Siemens.Engineering.Base.dll')) {
                    $found += [pscustomobject]@{ Dir = $net; Ver = [int]([regex]::Match($portal.Name, 'V(\d+)').Groups[1].Value) }
                }
            }
        }
    }
    if ($found.Count -eq 0) { return $null }
    return ($found | Sort-Object Ver -Descending | Select-Object -First 1).Dir
}

Write-Host '==============================================' -ForegroundColor White
Write-Host ' TIA Portal MCP server - installer' -ForegroundColor White
Write-Host '==============================================' -ForegroundColor White

# ---------------------------------------------------------------- 1. environment
Write-Step 'Checking PowerShell'
if ($PSVersionTable.PSVersion.Major -lt 5) {
    Write-Bad "PowerShell $($PSVersionTable.PSVersion) is too old; 5.1 or newer is required."
    exit 1
}
Write-Ok "PowerShell $($PSVersionTable.PSVersion)"

# ---------------------------------------------------------------- 2. source files
Write-Step 'Checking package files'
$srcServer = Join-Path $PSScriptRoot 'tia-portal-mcp-server.ps1'
$srcVerify = Join-Path $PSScriptRoot 'verify.ps1'
if (-not (Test-Path -LiteralPath $srcServer)) {
    Write-Bad "tia-portal-mcp-server.ps1 not found next to install.ps1 ($PSScriptRoot)."
    exit 1
}
Write-Ok "server script present ($([math]::Round((Get-Item $srcServer).Length / 1KB, 1)) KB)"

# ---------------------------------------------------------------- 2b. mark-of-the-web
Write-Step 'Clearing Mark-of-the-Web'
try {
    Get-ChildItem -LiteralPath $PSScriptRoot -Recurse -File -ErrorAction SilentlyContinue | Unblock-File -ErrorAction SilentlyContinue
    Write-Ok 'package files unblocked'
} catch {
    Write-Warn2 "could not clear Mark-of-the-Web: $($_.Exception.Message)"
}

# ---------------------------------------------------------------- 3. copy files
Write-Step "Installing to $InstallDir"
if (-not (Test-Path -LiteralPath $InstallDir)) { New-Item -ItemType Directory -Path $InstallDir -Force | Out-Null }
$dstServer = Join-Path $InstallDir 'tia-portal-mcp-server.ps1'
Copy-Item -LiteralPath $srcServer -Destination $dstServer -Force
if (Test-Path -LiteralPath $srcVerify) { Copy-Item -LiteralPath $srcVerify -Destination (Join-Path $InstallDir 'verify.ps1') -Force }
$srcReadme = Join-Path $PSScriptRoot 'README.md'
if (Test-Path -LiteralPath $srcReadme) { Copy-Item -LiteralPath $srcReadme -Destination (Join-Path $InstallDir 'README.md') -Force }
$srcPwdHelper = Join-Path $PSScriptRoot 'set-project-password.ps1'
if (Test-Path -LiteralPath $srcPwdHelper) {
    Copy-Item -LiteralPath $srcPwdHelper -Destination (Join-Path $InstallDir 'set-project-password.ps1') -Force
    Write-Ok 'password helper copied to the install folder'
}
Write-Ok "server copied to $dstServer"

if ([string]::IsNullOrWhiteSpace($WorkspaceRoot)) { $WorkspaceRoot = $InstallDir }
$WorkspaceRoot = [System.IO.Path]::GetFullPath($WorkspaceRoot)
if (-not (Test-Path -LiteralPath $WorkspaceRoot)) { New-Item -ItemType Directory -Path $WorkspaceRoot -Force | Out-Null }
Write-Ok "workspace root: $WorkspaceRoot"

# ---------------------------------------------------------------- 4. allowlist
Write-Step 'Configuring the project allowlist'
$allowFile = Join-Path $InstallDir 'allowed_projects.json'
$projects = @()
if (Test-Path -LiteralPath $allowFile) {
    try {
        $doc = Get-Content $allowFile -Raw | ConvertFrom-Json
        if ($doc.projects) { $projects = @($doc.projects | ForEach-Object { [string]$_ }) }
    } catch { }
}
if (-not [string]::IsNullOrWhiteSpace($ProjectPath)) {
    foreach ($p in ($ProjectPath -split '[,;]')) {
        $t = $p.Trim()
        if ([string]::IsNullOrWhiteSpace($t)) { continue }
        $full = [System.IO.Path]::GetFullPath($t)
        if (-not (Test-Path -LiteralPath $full)) { Write-Warn2 "project not found (still allowlisted): $full" }
        if ($projects -notcontains $full) { $projects += $full }
    }
}
@{
    updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    projects  = @($projects)
} | ConvertTo-Json -Depth 5 | Set-Content -Path $allowFile -Encoding UTF8
if ($projects.Count -eq 0) {
    Write-Warn2 "allowlist is empty - every project is blocked until you add one to:"
    Write-Host "          $allowFile" -ForegroundColor DarkGray
} else {
    Write-Ok "$($projects.Count) project(s) allowlisted"
}

# ---------------------------------------------------------------- 5. Openness
Write-Step 'Checking TIA Portal Openness'
$apiDir = Find-OpennessApiDir
if ($apiDir) {
    Write-Ok "Openness found: $apiDir"
} else {
    Write-Warn2 'TIA Portal Openness not found. The 18 in-house tools will report an error.'
    Write-Host '          Install TIA Portal, or set TIA_OPENNESS_API_DIR to the net48 folder.' -ForegroundColor DarkGray
}

# ---------------------------------------------------------------- 6. upstream tool
Write-Step 'Checking the upstream TiaMcpServer tool'
$dotnet = Get-Command dotnet -ErrorAction SilentlyContinue
$upstreamOk = $false
$bundledSrc = Join-Path $PSScriptRoot 'vendor\upstream'
$bundledDll = Join-Path $bundledSrc 'TiaMcpServer.dll'

if (-not $dotnet) {
    Write-Warn2 'dotnet is not on PATH. The 19 upstream tools will be unavailable.'
} elseif (Test-Path -LiteralPath $bundledDll) {
    # Preferred path: ship the upstream with the package, install nothing globally.
    $bundledDst = Join-Path $InstallDir 'vendor\upstream'
    if (-not (Test-Path -LiteralPath (Join-Path $bundledDst 'TiaMcpServer.dll'))) {
        New-Item -ItemType Directory -Path $bundledDst -Force | Out-Null
        Copy-Item -Path (Join-Path $bundledSrc '*') -Destination $bundledDst -Recurse -Force
    }
    $upstreamOk = $true
    Write-Ok 'using the bundled upstream (no dotnet tool install needed)'
} else {
    $listed = ''
    try { $listed = (& dotnet tool list --global 2>$null | Out-String) } catch { }
    if ($listed -match 'tiamcpserver') {
        $upstreamOk = $true
        Write-Ok 'TiaMcpServer is already installed'
    } else {
        $vendor = Join-Path $PSScriptRoot 'vendor'
        # The .exe build flattens folders, so also look next to the script itself.
        $nupkg = Get-ChildItem -LiteralPath $vendor -Filter 'tiamcpserver*.nupkg' -ErrorAction SilentlyContinue | Select-Object -First 1
        if (-not $nupkg) { $nupkg = Get-ChildItem -LiteralPath $PSScriptRoot -Filter 'tiamcpserver*.nupkg' -ErrorAction SilentlyContinue | Select-Object -First 1 }
        if (-not $nupkg) { $vendor = $PSScriptRoot }
        $installed = $false
        if ($nupkg) {
            Write-Host "   installing offline from $($nupkg.Name) ..." -ForegroundColor DarkGray
            & dotnet tool install --global TiaMcpServer --version $pkgVersion --add-source $vendor 2>&1 | ForEach-Object { Write-Host "   $_" -ForegroundColor DarkGray }
            if ($LASTEXITCODE -eq 0) { $installed = $true }
        }
        if (-not $installed) {
            Write-Host '   trying the NuGet feed ...' -ForegroundColor DarkGray
            & dotnet tool install --global TiaMcpServer --version $pkgVersion 2>&1 | ForEach-Object { Write-Host "   $_" -ForegroundColor DarkGray }
            if ($LASTEXITCODE -eq 0) { $installed = $true }
        }
        if ($installed) { $upstreamOk = $true; Write-Ok 'TiaMcpServer installed' }
        else { Write-Warn2 'could not install TiaMcpServer; the 19 upstream tools will be unavailable' }
    }
}

# ---------------------------------------------------------------- 7. Claude Code
Write-Step 'Registering with Claude Code'
$serverArgs = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', $dstServer)
if ($WorkspaceRoot -ne $InstallDir) { $serverArgs += @('-WorkspaceRoot', $WorkspaceRoot) }
$serverArgs += @('-AccessMode', $AccessMode)
if (-not [string]::IsNullOrWhiteSpace($DocsRoot)) {
    if (Test-Path -LiteralPath $DocsRoot) {
        $serverArgs += @('-DocsRoot', [System.IO.Path]::GetFullPath($DocsRoot))
    } else {
        Write-Warn2 "docs root not found, docs tools will be unavailable: $DocsRoot"
    }
}
$claude = Get-Command claude -ErrorAction SilentlyContinue
if ($NoRegister) {
    Write-Warn2 'skipped (-NoRegister)'
} elseif (-not $claude) {
    Write-Warn2 'the claude CLI is not on PATH; register manually with the command below'
} else {
    try { & claude mcp remove $serverName --scope $Scope 2>&1 | Out-Null } catch { }
    $out = & claude mcp add --scope $Scope $serverName -- powershell.exe @serverArgs 2>&1 | Out-String
    if ($out -match 'Added|added') { Write-Ok "registered as '$serverName' (scope: $Scope)" }
    else { Write-Warn2 "registration returned: $($out.Trim())" }
}

Write-Host ''
Write-Host '   Manual registration command (if needed):' -ForegroundColor DarkGray
$quotedArgs = $serverArgs | ForEach-Object { if ($_ -match '\s') { '"' + $_ + '"' } else { $_ } }
Write-Host ('   claude mcp add --scope {0} {1} -- powershell.exe {2}' -f $Scope, $serverName, ($quotedArgs -join ' ')) -ForegroundColor DarkGray

# ---------------------------------------------------------------- 8. verify
if (-not $SkipVerify) {
    Write-Step 'Running the self-test'
    if (Test-Path -LiteralPath $srcVerify) {
        & powershell.exe -NoProfile -ExecutionPolicy Bypass -File (Join-Path $InstallDir 'verify.ps1') -ServerPath $dstServer
        if ($LASTEXITCODE -ne 0) { Write-Warn2 'self-test reported a problem (see above)' }
    } else {
        Write-Warn2 'verify.ps1 is missing from the package'
    }
}

# ---------------------------------------------------------------- 8b. skill (optional)
$skillDestName = 'tia-portal-engineering'
if ($InstallSkill) {
    Write-Step 'Installing tia-portal-engineering skill'
    $skillSrc = $null
    foreach ($cand in @((Join-Path $PSScriptRoot "skills\$skillDestName"),
                        (Join-Path (Split-Path -Parent (Split-Path -Parent $PSScriptRoot)) "skills\$skillDestName"))) {
        if (Test-Path -LiteralPath (Join-Path $cand 'SKILL.md')) { $skillSrc = $cand; break }
    }
    if (-not $skillSrc) {
        Write-Warn2 "skill not found (looked in dist\skills and repo-root skills\); install manually from the repository"
    } else {
        $skillsRoot = if (-not [string]::IsNullOrWhiteSpace($SkillInstallDir)) { $SkillInstallDir } else { Join-Path $env:USERPROFILE '.agents\skills' }
        $skillDst = Join-Path $skillsRoot $skillDestName
        if (Test-Path -LiteralPath $skillDst) { Remove-Item -LiteralPath $skillDst -Recurse -Force }
        Copy-Item -LiteralPath $skillSrc -Destination $skillDst -Recurse -Force
        Write-Ok "installed to $skillDst"
        Write-Host "   Restart your MCP client to pick the skill up. For Claude Code, copy the same folder to %USERPROFILE%\.claude\skills\." -ForegroundColor DarkGray
    }
}

# ---------------------------------------------------------------- 9. summary
Write-Host "`n==============================================" -ForegroundColor White
Write-Host ' Done' -ForegroundColor White
Write-Host '==============================================' -ForegroundColor White
Write-Host " Server      : $dstServer"
Write-Host " Workspace   : $WorkspaceRoot"
Write-Host " Allowlist   : $allowFile"
Write-Host " Access mode : $AccessMode$(if ($AccessMode -eq 'read-write') { ' (mutations are allowed; a project backup is taken before the first one)' } else { ' (every mutation is refused)' })"
Write-Host " Docs        : $(if ($DocsRoot) { $DocsRoot } elseif (Test-Path (Join-Path $InstallDir 'docs')) { Join-Path $InstallDir 'docs' } else { 'none (drop the corpus in ' + (Join-Path $InstallDir 'docs') + ' or pass -DocsRoot)' })"
Write-Host " Skill       : $(if ($InstallSkill) { Join-Path (if (-not [string]::IsNullOrWhiteSpace($SkillInstallDir)) { $SkillInstallDir } else { Join-Path $env:USERPROFILE '.agents\skills' }) $skillDestName } else { 'not installed (pass -InstallSkill)' })"
Write-Host " Openness    : $(if ($apiDir) { $apiDir } else { 'not found' })"
Write-Host " Upstream    : $(if ($upstreamOk) { 'ready' } else { 'missing (19 tools unavailable)' })"

if (Test-Bitdefender) {
    Write-Host ''
    Write-Host ' Bitdefender detected.' -ForegroundColor Yellow
    Write-Host ' If anything is blocked or quarantined, add these folders as exceptions:' -ForegroundColor Yellow
    Write-Host "   $InstallDir" -ForegroundColor Yellow
    if ($WorkspaceRoot -ne $InstallDir) { Write-Host "   $WorkspaceRoot" -ForegroundColor Yellow }
    Write-Host '   Bitdefender > Protection > Antivirus > Settings > Manage exceptions' -ForegroundColor DarkGray
    Write-Host ' This package adds no executable of its own: only .ps1/.cmd scripts and .dll data.' -ForegroundColor DarkGray
    Write-Host ' The single .exe under vendor\upstream\openness-worker ships with the upstream' -ForegroundColor DarkGray
    Write-Host ' TiaMcpServer package; if Bitdefender quarantines it, the 21 native tools still work.' -ForegroundColor DarkGray
}

Write-Host ''
Write-Host ' Next steps:' -ForegroundColor Cyan
Write-Host '   1. Open your project in the TIA Portal GUI (the server attaches to it).'
Write-Host '   2. Run: claude mcp list     (expect: tia-portal  Connected)'
Write-Host '   3. In Claude Code, ask it to call tia_portal_status.'
