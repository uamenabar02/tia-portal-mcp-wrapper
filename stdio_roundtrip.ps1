# Mini stdio round-trip: sends one line, expects one response line.
param([string]$ScriptFile)
$ErrorActionPreference = 'Stop'
$psi = New-Object System.Diagnostics.ProcessStartInfo
$psi.FileName = 'powershell.exe'
$psi.Arguments = @('-NoProfile','-ExecutionPolicy','Bypass','-File', "`"$ScriptFile`"")
$psi.UseShellExecute = $false
$psi.RedirectStandardInput = $true
$psi.RedirectStandardOutput = $true
$psi.RedirectStandardError = $true
$p = New-Object System.Diagnostics.Process
$p.StartInfo = $psi
$null = $p.Start()
$stderrTask = $p.StandardError.ReadToEndAsync()

$p.StandardInput.WriteLine('hello from stdio client')
$p.StandardInput.Flush()

$outTask = $p.StandardOutput.ReadLineAsync()
if (-not $outTask.Wait(20000)) { "STDOUT TIMEOUT" } else { "STDOUT: " + $outTask.Result }

try { $p.StandardInput.Close() } catch {}
if (-not $p.WaitForExit(5000)) { $p.Kill() }
"--- stderr ---"
try { $stderrTask.Result } catch {}
