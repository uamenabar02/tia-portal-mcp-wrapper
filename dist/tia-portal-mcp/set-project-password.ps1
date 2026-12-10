# Stores a secret for ONE TIA Portal project.
# The secret is encrypted with Windows DPAPI for the current user and is bound
# to the project path. It is never printed, logged or sent anywhere.
#
# Two kinds are supported, and they are different passwords by design:
#   plc    - the PLC configuration password (default)
#   safety - the F-program (safety offline program) password, used by
#            tia_portal_safety_login to log on before editing F-blocks
#
# Usage:
#   powershell -NoProfile -ExecutionPolicy Bypass -File set-project-password.ps1 `
#       -ProjectPath "D:\TiaProjects\Demo\Demo.ap21" [-Kind safety]
#   (you will be prompted securely for the password)
#
# To remove a stored password, pass -Clear.
[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$ProjectPath,
    [ValidateSet('plc', 'safety')]
    [string]$Kind = 'plc',
    [switch]$Clear,
    [string]$SecretsPath = (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\project-secrets.json')
)

$ErrorActionPreference = 'Stop'
Add-Type -AssemblyName System.Security

$full = [System.IO.Path]::GetFullPath($ProjectPath)
$key = $full.ToLowerInvariant()
# Same key scheme as the MCP server (Get-SecretStoreKey): 'plc' is stored under the
# bare project path, every other kind is prefixed so the two can never be confused.
if ($Kind -ne 'plc') { $key = "$Kind|$key" }

$doc = @{ projects = @{}; updatedAt = $null }
if (Test-Path -LiteralPath $SecretsPath) {
    try {
        $d = Get-Content -LiteralPath $SecretsPath -Raw | ConvertFrom-Json
        if ($d.updatedAt) { $doc.updatedAt = [string]$d.updatedAt }
        if ($d.projects) {
            foreach ($p in $d.projects.PSObject.Properties) {
                $doc.projects[$p.Name] = @{ cipher = [string]$p.Value.cipher; updatedAt = [string]$p.Value.updatedAt }
            }
        }
    } catch { }
}

if ($Clear) {
    [void]$doc.projects.Remove($key)
    $action = 'removed'
} else {
    $label = if ($Kind -eq 'safety') { 'F-program (safety) password' } else { 'PLC configuration password' }
    $secure = Read-Host "$label for $full" -AsSecureString
    if ($secure.Length -eq 0) { throw 'Empty password. Use -Clear to remove an existing one.' }
    $ptr = [System.Runtime.InteropServices.Marshal]::SecureStringToBSTR($secure)
    try { $plain = [System.Runtime.InteropServices.Marshal]::PtrToStringBSTR($ptr) }
    finally { [System.Runtime.InteropServices.Marshal]::ZeroFreeBSTR($ptr) }
    try {
        $entropy = [System.Text.Encoding]::UTF8.GetBytes($key)
        $bytes = [System.Text.Encoding]::UTF8.GetBytes($plain)
        $enc = [System.Security.Cryptography.ProtectedData]::Protect($bytes, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        $doc.projects[$key] = @{ cipher = [Convert]::ToBase64String($enc); updatedAt = (Get-Date).ToUniversalTime().ToString('o') }
    } finally {
        $plain = $null
    }
    $action = 'stored'
}

$dir = Split-Path -Parent $SecretsPath
if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
$doc.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
$doc | ConvertTo-Json -Depth 6 -Compress | Set-Content -LiteralPath $SecretsPath -Encoding UTF8
try {
    $acl = Get-Acl -LiteralPath $SecretsPath
    $acl.SetAccessRuleProtection($true, $false)
    $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
    $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
    Set-Acl -LiteralPath $SecretsPath -AclObject $acl
} catch { }

Write-Host "$($Kind) password $action for $full"
Write-Host "Store: $SecretsPath"
