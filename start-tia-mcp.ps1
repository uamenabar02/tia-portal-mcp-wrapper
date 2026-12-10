<#
  Desktop launcher: TIA Portal MCP browser GUI + MCP server.
  Starts dashboard.ps1, an HTTP host that opens http://127.0.0.1:8787/ (or the
  next free port) in your browser and runs tool probes through the real
  tia-portal-mcp-server.ps1 as a child process. No TIA Portal GUI is started.
#>
$ErrorActionPreference = 'Stop'

$dashboard = Join-Path $PSScriptRoot 'dashboard.ps1'
if (-not (Test-Path -LiteralPath $dashboard)) { throw "Missing dashboard script: $dashboard" }

$dashboardDir = Split-Path -Parent $dashboard
Write-Host 'Starting the TIA Portal MCP dashboard ...' -ForegroundColor Cyan
Start-Process -FilePath 'powershell.exe' `
    -ArgumentList @('-NoProfile', '-ExecutionPolicy', 'RemoteSigned', '-NoExit', '-File', ('"' + $dashboard + '"')) `
    -WorkingDirectory $dashboardDir
Write-Host 'The dashboard opens the browser automatically. Close its console window to stop it.' -ForegroundColor Green
