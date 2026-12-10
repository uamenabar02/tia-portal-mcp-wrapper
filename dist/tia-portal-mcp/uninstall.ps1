#Requires -Version 5.1
<#
    Removes the Claude Code registration for the TIA Portal MCP server.
    Use -RemoveFiles to also delete the install folder.
#>
[CmdletBinding()]
param(
    [string]$InstallDir = (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp'),
    [ValidateSet('user', 'project', 'local')][string]$Scope = 'user',
    [switch]$RemoveFiles
)

$ErrorActionPreference = 'Continue'
$serverName = 'tia-portal'

$claude = Get-Command claude -ErrorAction SilentlyContinue
if ($claude) {
    $out = & claude mcp remove $serverName --scope $Scope 2>&1 | Out-String
    if ($out -match 'Removed|removed') { Write-Host "Removed '$serverName' from Claude Code ($Scope)." -ForegroundColor Green }
    else { Write-Host "claude mcp remove returned: $($out.Trim())" -ForegroundColor Yellow }
} else {
    Write-Host 'The claude CLI is not on PATH; remove the entry manually from your MCP config.' -ForegroundColor Yellow
}

if ($RemoveFiles) {
    if (Test-Path -LiteralPath $InstallDir) {
        Remove-Item -LiteralPath $InstallDir -Recurse -Force
        Write-Host "Deleted $InstallDir" -ForegroundColor Green
    } else {
        Write-Host "Nothing to delete at $InstallDir" -ForegroundColor Yellow
    }
}

Write-Host 'Note: the global dotnet tool TiaMcpServer is left installed.'
Write-Host 'Remove it with: dotnet tool uninstall --global TiaMcpServer'
