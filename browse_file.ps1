# Native File Explorer dialog for the dashboard's Projects panel.
# Runs as a short-lived STA helper; writes the chosen path (or empty string
# when cancelled) to -OutFile, then exits. The dashboard polls for the result.
param(
    [Parameter(Mandatory = $true)][string]$OutFile,
    [string]$InitialDir = ''
)

$ErrorActionPreference = 'Stop'
try { Add-Type -AssemblyName System.Windows.Forms } catch { }
try { [System.Windows.Forms.Application]::EnableVisualStyles() } catch { }

$dlg = New-Object System.Windows.Forms.OpenFileDialog
$dlg.Title = 'Select a TIA Portal project to allow'
$dlg.Filter = 'TIA Portal project (*.ap21)|*.ap21|All files (*.*)|*.*'
$dlg.CheckFileExists = $true
$dlg.Multiselect = $false
$dlg.RestoreDirectory = $false
if ($InitialDir -and (Test-Path -LiteralPath $InitialDir)) { $dlg.InitialDirectory = $InitialDir }

$picked = ''
try {
    $result = $dlg.ShowDialog()
    if ($result -eq [System.Windows.Forms.DialogResult]::OK) { $picked = [string]$dlg.FileName }
} finally {
    try { $dlg.Dispose() } catch { }
}

Set-Content -LiteralPath $OutFile -Value $picked -Encoding UTF8
