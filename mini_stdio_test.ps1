$ErrorActionPreference = 'Stop'
$stdinReader = [Console]::In
$stdoutWriter = [Console]::Out
[Console]::Error.WriteLine("assigned ok")
$line = $stdinReader.ReadLine()
[Console]::Error.WriteLine("got line: $line")
$stdoutWriter.WriteLine('{"ok":true,"echo":"responded"}')
$stdoutWriter.Flush()
[Console]::Error.WriteLine("responded to stderr")
