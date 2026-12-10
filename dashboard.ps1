# TIA Portal MCP Dashboard - HTTP host + probe runner.
# Shows at a glance which MCP tools work against the live TIA Portal project.
#
# Usage:  powershell.exe -NoProfile -ExecutionPolicy Bypass -File dashboard.ps1
#         then open http://127.0.0.1:8787/
#
# Probes run through the REAL MCP server (tia-portal-mcp-server.ps1) as a child
# process - the same path the agents use. One probe at a time; the HTTP API stays
# responsive via a single-threaded event loop (WaitAny over HTTP + MCP tasks).

param(
    [int]$PreferredPort = 8787,
    [string]$McpServerPath = (Join-Path $PSScriptRoot 'tia-portal-mcp-server.ps1'),
    [string]$CatalogPath = (Join-Path $PSScriptRoot 'probe_catalog.json'),
    [string]$ResultsPath = (Join-Path $PSScriptRoot 'probe_results.json'),
    [string]$AllowedPath = (Join-Path $PSScriptRoot 'allowed_projects.json'),
    [string]$HtmlPath = (Join-Path $PSScriptRoot 'dashboard.html'),
    # Per-project PLC passwords, encrypted with DPAPI (CurrentUser). Never leave this machine/user.
    [string]$SecretsPath = (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\project-secrets.json')
)

$ErrorActionPreference = 'Stop'
try { [Console]::OutputEncoding = [System.Text.Encoding]::UTF8 } catch { }

# ---- Siemens Openness assemblies (process enumeration only; never attaches) ----
$apiDir = 'C:\Program Files\Siemens\Automation\Portal V21\PublicAPI\V21\net48'
Get-ChildItem $apiDir -Filter 'Siemens.Engineering*.dll' | ForEach-Object {
    try { [void][System.Reflection.Assembly]::LoadFrom($_.FullName) } catch { }
}

# ============================ state ============================
$script:results = @{ }           # toolName -> result hashtable
$script:log = New-Object System.Collections.Generic.List[object]
$script:queue = New-Object System.Collections.Generic.List[object]
$script:active = $null           # @{ tool; id; probe; args; startedUtc; sent }
$script:mcpProc = $null
$script:mcpRead = $null
$script:mcpIdSeq = 0
$script:initId = $null
$script:listId = $null
$script:hsState = 'idle'         # idle | wait_init | wait_list | ready
$script:toolCatalog = $null      # tools from the server's tools/list
$script:lastSpawn = [DateTime]::MinValue
$script:tiaCache = @{ at = [DateTime]::MinValue; data = $null }
$script:browse = $null            # pending native file dialog
$script:running = $true
# Loopback-only UI, but still require a token for mutations so a third-party page
# cannot POST to it (the HTML carries the token in a <meta> tag).
$script:csrfToken = [guid]::NewGuid().ToString('N')

function Add-Log {
    param($tool, $verdict, $message)
    $script:log.Add(@{ at = (Get-Date).ToUniversalTime().ToString('o'); tool = $tool; verdict = $verdict; message = $message })
    while ($script:log.Count -gt 300) { $script:log.RemoveAt(0) }
}

function Save-State {
    try {
        @{ updatedAt = (Get-Date).ToUniversalTime().ToString('o'); results = $script:results; log = $script:log } |
            ConvertTo-Json -Depth 12 -Compress | Set-Content -Path $ResultsPath -Encoding UTF8
    } catch { }
}

function Load-State {
    if (Test-Path $ResultsPath) {
        try {
            $doc = Get-Content $ResultsPath -Raw | ConvertFrom-Json
            if ($doc.results) {
                foreach ($p in $doc.results.PSObject.Properties) {
                    $e = $p.Value
                    $script:results[$p.Name] = @{ tool = $e.tool; verdict = $e.verdict; at = $e.at; durationMs = $e.durationMs; detail = $e.detail; response = $e.response; source = $e.source }
                }
            }
            if ($doc.log) { foreach ($l in $doc.log) { $script:log.Add($l) } }
        } catch { }
    }
}

# ---- allowlist (dashboard-side copy of the server's rules) ----
function Get-AllowedProjects {
    $list = New-Object System.Collections.Generic.List[string]
    try {
        if (Test-Path $AllowedPath) {
            $doc = Get-Content $AllowedPath -Raw | ConvertFrom-Json
            if ($doc.projects) { foreach ($p in $doc.projects) { $list.Add([string]$p) } }
        }
    } catch { }
    return ,$list.ToArray()
}

function Test-AllowedProject([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    foreach ($p in (Get-AllowedProjects)) { if ($path -like $p) { return $true } }
    return $false
}

# ---- per-project PLC passwords (DPAPI, CurrentUser) -------------------
# The dashboard never writes a password to the allowlist file or the log.
# Each ciphertext is bound to its project path so blobs cannot be swapped.
function Get-SecretKey([string]$projectPath) {
    $full = $projectPath
    try { $full = [System.IO.Path]::GetFullPath($projectPath) } catch { }
    return $full.ToLowerInvariant()
}

function Get-ProjectSecrets {
    $doc = @{ projects = @{}; updatedAt = $null }
    try {
        if (Test-Path -LiteralPath $SecretsPath) {
            $d = Get-Content -LiteralPath $SecretsPath -Raw | ConvertFrom-Json
            if ($d.updatedAt) { $doc.updatedAt = [string]$d.updatedAt }
            if ($d.projects) {
                foreach ($p in $d.projects.PSObject.Properties) {
                    $doc.projects[$p.Name] = @{ cipher = [string]$p.Value.cipher; updatedAt = [string]$p.Value.updatedAt }
                }
            }
        }
    } catch { }
    return $doc
}

function Save-ProjectSecrets($doc) {
    $dir = Split-Path -Parent $SecretsPath
    if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
    $doc.updatedAt = (Get-Date).ToUniversalTime().ToString('o')
    $doc | ConvertTo-Json -Depth 6 -Compress | Set-Content -LiteralPath $SecretsPath -Encoding UTF8
    # Restrict to the current user where the platform allows it.
    try {
        $acl = Get-Acl -LiteralPath $SecretsPath
        $acl.SetAccessRuleProtection($true, $false)
        $me = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        $acl.AddAccessRule((New-Object System.Security.AccessControl.FileSystemAccessRule($me, 'FullControl', 'Allow')))
        Set-Acl -LiteralPath $SecretsPath -AclObject $acl
    } catch { }
}

function Set-ProjectPassword([string]$projectPath, [string]$password) {
    Add-Type -AssemblyName System.Security
    $key = Get-SecretKey $projectPath
    $doc = Get-ProjectSecrets
    if ([string]::IsNullOrEmpty($password)) {
        [void]$doc.projects.Remove($key)
    } else {
        $entropy = [System.Text.Encoding]::UTF8.GetBytes($key)
        $plain = [System.Text.Encoding]::UTF8.GetBytes($password)
        $enc = [System.Security.Cryptography.ProtectedData]::Protect($plain, $entropy, [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        $doc.projects[$key] = @{ cipher = [Convert]::ToBase64String($enc); updatedAt = (Get-Date).ToUniversalTime().ToString('o') }
    }
    Save-ProjectSecrets $doc
}

function Get-ProjectSecretsView {
    $doc = Get-ProjectSecrets
    $view = @()
    foreach ($p in (Get-AllowedProjects)) {
        $key = Get-SecretKey $p
        $entry = $null
        if ($doc.projects.ContainsKey($key)) { $entry = $doc.projects[$key] }
        $view += @{ projectPath = $p; configured = ($null -ne $entry); updatedAt = $(if ($entry) { $entry.updatedAt } else { $null }) }
    }
    return ,$view
}

# ============================ MCP child ============================
function Start-McpChild {
    if ($script:mcpProc -and -not $script:mcpProc.HasExited) { return }
    if (((Get-Date) - $script:lastSpawn).TotalMilliseconds -lt 3000) { return }
    $script:lastSpawn = Get-Date
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe"
    $psi.Arguments = @('-NoProfile', '-ExecutionPolicy', 'Bypass', '-File', "`"$McpServerPath`"")
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $PSScriptRoot
    $script:mcpProc = New-Object System.Diagnostics.Process
    $script:mcpProc.StartInfo = $psi
    $null = $script:mcpProc.Start()
    $script:mcpRead = $script:mcpProc.StandardOutput.ReadLineAsync()
    $script:hsState = 'idle'
    $script:mcpIdSeq = 0
    $script:active = $null
    Add-Log '<server>' 'INFO' ("MCP child spawned (pid {0})" -f $script:mcpProc.Id)
}

function Mcp-Send {
    param($method, $mcpParams)
    if (-not $script:mcpProc -or $script:mcpProc.HasExited) { return $null }
    $script:mcpIdSeq++
    $msg = @{ jsonrpc = '2.0'; id = $script:mcpIdSeq; method = $method; params = $mcpParams }
    $script:mcpProc.StandardInput.WriteLine(($msg | ConvertTo-Json -Depth 30 -Compress))
    $script:mcpProc.StandardInput.Flush()
    return $script:mcpIdSeq
}

function Mcp-Notify {
    param($method, $mcpParams)
    if (-not $script:mcpProc -or $script:mcpProc.HasExited) { return }
    $msg = @{ jsonrpc = '2.0'; method = $method }
    if ($null -ne $mcpParams) { $msg.params = $mcpParams }
    $script:mcpProc.StandardInput.WriteLine(($msg | ConvertTo-Json -Depth 30 -Compress))
    $script:mcpProc.StandardInput.Flush()
}

function On-McpLine {
    param([string]$line)
    if ([string]::IsNullOrWhiteSpace($line)) { return }
    $msg = $null
    try { $msg = $line | ConvertFrom-Json } catch { return }
    if ($null -eq $msg -or $null -eq $msg.id) { return }   # notifications ignored

    if ($script:hsState -eq 'wait_init' -and $msg.id -eq $script:initId) {
        Mcp-Notify 'notifications/initialized' $null
        $script:listId = Mcp-Send 'tools/list' @{ }
        if ($script:listId) { $script:hsState = 'wait_list' }
        return
    }
    if ($script:hsState -eq 'wait_list' -and $msg.id -eq $script:listId) {
        if ($msg.result -and $msg.result.tools) {
            $script:toolCatalog = @($msg.result.tools)
            Add-Log '<server>' 'INFO' ("tools/list: {0} tools" -f $script:toolCatalog.Count)
        }
        $script:hsState = 'ready'
        return
    }
    if ($script:active -and $msg.id -eq $script:active.id) {
        Complete-Probe $msg
    }
    # anything else (e.g. tia-mcp elicitation requests we cannot answer) is dropped
}

function Drive-State {
    # keep a read task armed
    if ($null -eq $script:mcpRead -and $script:mcpProc -and -not $script:mcpProc.HasExited) {
        $script:mcpRead = $script:mcpProc.StandardOutput.ReadLineAsync()
    }
    # respawn dead child
    if ($script:mcpProc -and $script:mcpProc.HasExited) {
        Add-Log '<server>' 'WARN' 'MCP child exited; respawning'
        try { $script:mcpProc.Dispose() } catch { }
        $script:mcpProc = $null; $script:mcpRead = $null
        Start-McpChild
        return
    }
    if (-not $script:mcpProc) { Start-McpChild; return }

    # handshake progression
    if ($script:hsState -eq 'idle' -and $script:mcpRead) {
        $script:initId = Mcp-Send 'initialize' @{
            protocolVersion = '2024-11-05'; capabilities = @{ };
            clientInfo = @{ name = 'mcp-dashboard'; version = '1.0' } }
        if ($script:initId) { $script:hsState = 'wait_init' }
        return
    }

    if ($script:hsState -ne 'ready') { return }

    # start next queued probe
    if (-not $script:active -and $script:queue.Count -gt 0) {
        $item = $script:queue[0]
        $script:queue.RemoveAt(0)
        $id = Mcp-Send 'tools/call' @{ name = $item.tool; arguments = $item.args }
        if ($null -eq $id) {
            Set-Result $item.tool 'FAIL' 0 'MCP child not available' $null $item.kind
            return
        }
        $script:active = @{ tool = $item.tool; id = $id; probe = $item.probe; args = $item.args; startedUtc = [DateTime]::UtcNow; kind = $item.kind }
        Add-Log $item.tool 'RUN' ('probe started ({0})' -f $item.kind)
        return
    }

    # probe timeout
    if ($script:active) {
        $elapsedMs = ((Get-Date).ToUniversalTime() - $script:active.startedUtc).TotalMilliseconds
        $limit = 120000
        if ($script:active.probe -and $script:active.probe.timeoutMs) { $limit = [int]$script:active.probe.timeoutMs }
        if ($elapsedMs -gt $limit) {
            $msg = ("no response within {0}s" -f [int]($limit / 1000))
            Set-Result $script:active.tool 'FAIL' ([int]$elapsedMs) $msg $null $script:active.kind
            $script:active = $null
        }
    }
}

# ============================ probes ============================
function Set-Result {
    param($tool, $verdict, $durationMs, $detail, $response, $kind)
    $prev = $script:results[$tool]
    $script:results[$tool] = @{
        tool = $tool; verdict = $verdict; at = (Get-Date).ToUniversalTime().ToString('o')
        durationMs = [int]$durationMs; detail = [string]$detail
        response = $response; source = $prev.source; kind = $kind
    }
    Add-Log $tool $verdict $detail
    Save-State
}

function Complete-Probe {
    param($msg)
    $act = $script:active
    $script:active = $null
    if (-not $act) { return }
    $durMs = [int](((Get-Date).ToUniversalTime() - $act.startedUtc).TotalMilliseconds)
    $r = Classify-Response $act.probe $msg
    Set-Result $act.tool $r.verdict $durMs $r.detail $r.response $act.kind
}

function Classify-Response {
    param($probe, $msg)
    $limitText = ''
    # 1) JSON-RPC error
    if ($msg.error) {
        $text = [string]$msg.error.message
        $v = Match-Env $text
        if ($v) { return @{ verdict = 'ENV'; detail = $text; response = $text } }
        return @{ verdict = 'FAIL'; detail = $text; response = $text }
    }
    # 2) result content
    $text = ''
    try {
        $ct = @($msg.result.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
        if ($ct) { $text = [string]$ct.text }
    } catch { }
    if ($text) { $limitText = $text; if ($limitText.Length -gt 6000) { $limitText = $limitText.Substring(0, 6000) } }

    $doc = $null
    try { $doc = $text | ConvertFrom-Json } catch { }
    if ($doc -and ($doc.PSObject.Properties['success'])) {
        if ($doc.success) {
            $warn = ''
            if ($doc.warnings) { $warn = ($doc.warnings -join ' | ') }
            return @{ verdict = 'PASS'; detail = ('ok' + $(if ($warn) { ' - ' + $warn })); response = $limitText }
        }
        $cat = ''; $fmsg = ''
        if ($doc.failure) {
            if ($doc.failure.category) { $cat = [string]$doc.failure.category }
            if ($doc.failure.message) { $fmsg = [string]$doc.failure.message }
        }
        $combined = ($cat + ' ' + $fmsg).Trim()
        if ($cat -eq 'validation_error') { return @{ verdict = 'ARGS'; detail = $combined; response = $limitText } }
        if ($cat -in @('binding_conflict', 'portal_lost', 'access_denied', 'cursor_binding_mismatch')) {
            return @{ verdict = 'ENV'; detail = $combined; response = $limitText }
        }
        $v = Match-Env $combined
        if ($v) { return @{ verdict = 'ENV'; detail = $combined; response = $limitText } }
        return @{ verdict = 'FAIL'; detail = $combined; response = $limitText }
    }
    # 3) plain text (native tools)
    if ($text) { return @{ verdict = 'PASS'; detail = ($text -split "`n" | Select-Object -First 1); response = $limitText } }
    return @{ verdict = 'FAIL'; detail = 'empty response'; response = '' }
}

function Match-Env([string]$text) {
    if (-not $text) { return $null }
    $patterns = @(
        'No running TIA Portal', 'No TIA Portal process', 'allowed-projects',
        'ALLOWED project', 'Project access denied', 'Access denied', 'could not verify bound project',
        'no bound project', 'access_denied', 'elicitation', 'confirmation was timed_out', 'timed_out',
        'portal_lost', 'binding_conflict', 'not in the allowed'
    )
    foreach ($p in $patterns) { if ($text -like "*$p*") { return $p } }
    return $null
}

function Initialize-Verdicts {
    foreach ($p in $script:catalog.probes) {
        if ($script:results.ContainsKey($p.name)) { continue }
        if ($p.needsArgs) {
            $script:results[$p.name] = @{ tool = $p.name; verdict = 'ARGS'; at = $null; durationMs = $null; detail = 'needs manual arguments (Inspector)'; response = $null; source = $p.category }
        } elseif ($p.access -ne 'read') {
            $script:results[$p.name] = @{ tool = $p.name; verdict = 'GATED'; at = $null; durationMs = $null; detail = 'manual run only'; response = $null; source = $p.category }
        } else {
            $script:results[$p.name] = @{ tool = $p.name; verdict = $null; at = $null; durationMs = $null; detail = $null; response = $null; source = $p.category }
        }
    }
}

# ============================ TIA enumeration ============================
function Get-TiaInstances {
    if (((Get-Date) - $script:tiaCache.at).TotalMilliseconds -lt 3000 -and $script:tiaCache.data) {
        return ,$script:tiaCache.data
    }
    $list = @()
    try {
        $procs = [Siemens.Engineering.TiaPortal]::GetProcesses()
        foreach ($pr in $procs) {
            $pp = $null
            try { if ($pr.ProjectPath) { $pp = $pr.ProjectPath.FullName } } catch { }
            $list += @{ pid = $pr.Id; projectPath = $pp; allowed = (Test-AllowedProject $pp) }
        }
    } catch {
        $list += @{ pid = $null; projectPath = $null; allowed = $false; error = $_.Exception.Message }
    }
    $script:tiaCache = @{ at = Get-Date; data = $list }
    return ,$list
}

# ============================ HTTP ============================
function Send-Json {
    param($res, [int]$code, $obj)
    $json = $obj | ConvertTo-Json -Depth 30 -Compress
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($json)
    $res.StatusCode = $code
    $res.ContentType = 'application/json; charset=utf-8'
    $res.KeepAlive = $false
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.OutputStream.Close()
}

function Send-File {
    param($res, [string]$file, [string]$ctype)
    $bytes = [System.IO.File]::ReadAllBytes($file)
    $res.StatusCode = 200
    $res.ContentType = $ctype
    # Same-origin only: no wildcard CORS, otherwise any web page could call these
    # loopback mutation endpoints (including the per-project password store).
    $res.KeepAlive = $false
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.OutputStream.Close()
}

function Send-Html {
    param($res, [string]$file)
    $text = [System.IO.File]::ReadAllText($file)
    $text = $text.Replace('<meta name="csrf-token" content="">', ('<meta name="csrf-token" content="' + $script:csrfToken + '">'))
    $bytes = [System.Text.Encoding]::UTF8.GetBytes($text)
    $res.StatusCode = 200
    $res.ContentType = 'text/html; charset=utf-8'
    $res.KeepAlive = $false
    $res.ContentLength64 = $bytes.Length
    $res.OutputStream.Write($bytes, 0, $bytes.Length)
    $res.OutputStream.Close()
}

function Handle-Request {
    param($ctx)
    $req = $ctx.Request
    $res = $ctx.Response
    $path = $req.Url.AbsolutePath
    $method = $req.HttpMethod
    $body = @{}
    try {
        if ($req.HasEntityBody) {
            $sr = New-Object System.IO.StreamReader($req.InputStream, [System.Text.Encoding]::UTF8)
            $raw = $sr.ReadToEnd()
            if ($raw) { $body = $raw | ConvertFrom-Json }
        }
    } catch { Send-Json $res 400 @{ error = 'bad JSON body' }; return }

    try {
        if ($method -eq 'OPTIONS') { $res.StatusCode = 204; $res.Close(); return }

        if ($method -eq 'GET' -and ($path -eq '/' -or $path -eq '/dashboard.html')) {
            if (Test-Path $HtmlPath) { Send-Html $res $HtmlPath }
            else { Send-Json $res 404 @{ error = 'dashboard.html not found' } }
            return
        }
        if ($path -eq '/favicon.ico') { $res.StatusCode = 204; $res.Close(); return }

        if ($method -eq 'GET' -and $path -eq '/api/tia') {
            Send-Json $res 200 @{ instances = (Get-TiaInstances); allowedProjects = (Get-AllowedProjects) }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/tools') {
            $tools = @()
            foreach ($p in $script:catalog.probes) {
                $schema = $null; $desc = $p.note
                if ($script:toolCatalog) {
                    $t = $script:toolCatalog | Where-Object { $_.name -eq $p.name } | Select-Object -First 1
                    if ($t) { $schema = $t.inputSchema; if ($t.description) { $desc = $t.description } }
                }
                $tools += @{ name = $p.name; title = $p.title; summary = $p.summary; category = $p.category; access = $p.access; auto = $p.auto; confirm = $p.confirm; needsArgs = $p.needsArgs; note = $p.note; schema = $schema; description = $desc; result = $script:results[$p.name] }
            }
            Send-Json $res 200 @{ serverState = $script:hsState; toolCount = $(if ($script:toolCatalog) { $script:toolCatalog.Count } else { $null }); tools = $tools }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/results') {
            Send-Json $res 200 @{ results = $script:results; log = $script:log; active = $(if ($script:active) { @{ tool = $script:active.tool; kind = $script:active.kind; elapsedMs = [int](((Get-Date).ToUniversalTime() - $script:active.startedUtc).TotalMilliseconds) } } else { $null }); queued = $script:queue.Count; serverState = $script:hsState }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/projects') {
            Send-Json $res 200 @{ allowedProjects = (Get-AllowedProjects); instances = (Get-TiaInstances) }
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/projects') {
            $list = @()
            if ($body.projects) { $list = @($body.projects | ForEach-Object { [string]$_ } | Where-Object { $_.Trim() }) }
            @{ projects = $list; updatedAt = (Get-Date).ToUniversalTime().ToString('o') } |
                ConvertTo-Json -Depth 5 -Compress | Set-Content -Path $AllowedPath -Encoding UTF8
            $script:tiaCache.at = [DateTime]::MinValue
            Add-Log '<projects>' 'INFO' ('allowlist updated: ' + ($list -join '; '))
            Send-Json $res 200 @{ allowedProjects = (Get-AllowedProjects); instances = (Get-TiaInstances) }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/projects/secrets') {
            Send-Json $res 200 @{ secrets = (Get-ProjectSecretsView) }
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/projects/secrets') {
            $tok = [string]$req.Headers['X-CSRF-Token']
            if ($tok -ne $script:csrfToken) { Send-Json $res 403 @{ error = 'invalid CSRF token' }; return }
            $p = [string]$body.projectPath
            if (-not (Test-AllowedProject $p)) { Send-Json $res 403 @{ error = 'project is not in the allowlist' }; return }
            $pw = $null
            if ($null -ne $body.password) { $pw = [string]$body.password }
            try {
                Set-ProjectPassword $p $pw
                Add-Log '<secrets>' 'INFO' ("PLC password " + $(if ([string]::IsNullOrEmpty($pw)) { 'cleared' } else { 'updated' }) + " for " + $p)
            } catch {
                Send-Json $res 500 @{ error = $_.Exception.Message }
                return
            }
            Send-Json $res 200 @{ secrets = (Get-ProjectSecretsView) }
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/probe/all') {
            $queuedCount = 0
            foreach ($p in $script:catalog.probes) {
                if ($p.auto -and -not $p.needsArgs) {
                    $script:queue.Add(@{ tool = $p.name; probe = $p; args = $p.args; kind = 'probe' })
                    $queuedCount++
                }
            }
            Add-Log '<suite>' 'INFO' ("queued {0} auto probes" -f $queuedCount)
            Send-Json $res 200 @{ queued = $queuedCount }
            return
        }
        if ($method -eq 'POST' -and $path -like '/api/probe/*') {
            $tool = $path -replace '^/api/probe/', ''
            $p = $script:catalog.probes | Where-Object { $_.name -eq $tool } | Select-Object -First 1
            if (-not $p) { Send-Json $res 404 @{ error = "unknown tool: $tool" }; return }
            if ($p.confirm -and -not ($body.confirm)) { Send-Json $res 403 @{ error = 'lifecycle tool requires confirm:true' }; return }
            $argsToUse = $p.args
            if ($body.args) { $argsToUse = $body.args }
            if ($script:active) { Send-Json $res 409 @{ error = ("probe in progress: {0}" -f $script:active.tool) }; return }
            $script:queue.Add(@{ tool = $tool; probe = $p; args = $argsToUse; kind = 'probe' })
            Send-Json $res 200 @{ queued = $tool }
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/inspect') {
            $tool = [string]$body.tool
            if (-not $tool) { Send-Json $res 400 @{ error = 'tool required' }; return }
            if ($script:active) { Send-Json $res 409 @{ error = ("probe in progress: {0}" -f $script:active.tool) }; return }
            $p = $script:catalog.probes | Where-Object { $_.name -eq $tool } | Select-Object -First 1
            if (-not $p) { $p = @{ name = $tool; timeoutMs = 180000 } }
            $insArgs = @{ }
            if ($body.args) { $insArgs = $body.args }
            $script:queue.Add(@{ tool = $tool; probe = $p; args = $insArgs; kind = 'inspect' })
            Send-Json $res 200 @{ queued = $tool; kind = 'inspect' }
            return
        }
        if ($method -eq 'POST' -and $path -eq '/api/browse') {
            if ($script:browse -and $script:browse.proc -and -not $script:browse.proc.HasExited) {
                Send-Json $res 409 @{ error = 'a file dialog is already open' }; return
            }
            $token = [guid]::NewGuid().ToString('N')
            $outFile = Join-Path $env:TEMP ("tia_browse_$token.txt")
            $helper = Join-Path $PSScriptRoot 'browse_file.ps1'
            if (-not (Test-Path $helper)) { Send-Json $res 500 @{ error = 'browse_file.ps1 not found' }; return }
            $initDir = Join-Path (Split-Path $PSScriptRoot -Parent) 'TiaProjects'
            $argLine = @('-NoProfile', '-STA', '-ExecutionPolicy', 'Bypass', '-File', "`"$helper`"", '-OutFile', "`"$outFile`"")
            if (Test-Path $initDir) { $argLine += @('-InitialDir', "`"$initDir`"") }
            $proc = Start-Process -FilePath "$env:SystemRoot\System32\WindowsPowerShell\v1.0\powershell.exe" -ArgumentList $argLine -PassThru -WindowStyle Hidden
            $script:browse = @{ token = $token; outFile = $outFile; proc = $proc; startedUtc = [DateTime]::UtcNow }
            Add-Log '<browse>' 'INFO' 'native file dialog opened'
            Send-Json $res 200 @{ token = $token; done = $false }
            return
        }
        if ($method -eq 'GET' -and $path -eq '/api/browse/result') {
            $tok = [string]$req.QueryString['token']
            if (-not $script:browse -or $script:browse.token -ne $tok) { Send-Json $res 404 @{ error = 'unknown browse token' }; return }
            $b = $script:browse
            $elapsed = ((Get-Date).ToUniversalTime() - $b.startedUtc).TotalSeconds
            if (-not $b.proc.HasExited -and $elapsed -lt 600) { Send-Json $res 200 @{ done = $false }; return }
            $picked = $null
            try { if (-not $b.proc.HasExited) { $b.proc.Kill() } } catch { }
            try {
                if (Test-Path $b.outFile) {
                    $picked = (Get-Content $b.outFile -Raw).Trim()
                    Remove-Item $b.outFile -Force -ErrorAction SilentlyContinue
                }
            } catch { }
            $script:browse = $null
            Send-Json $res 200 @{ done = $true; path = $(if ($picked) { $picked } else { $null }) }
            return
        }
        Send-Json $res 404 @{ error = "not found: $method $path" }
    } catch {
        try { Send-Json $res 500 @{ error = $_.Exception.Message } } catch { }
    }
}

# ============================ startup ============================
Load-State
if (-not (Test-Path $CatalogPath)) { throw "probe_catalog.json not found: $CatalogPath" }
$script:catalog = Get-Content $CatalogPath -Raw | ConvertFrom-Json
Initialize-Verdicts

$listener = $null
$port = $null
foreach ($candidate in @($PreferredPort, 8791, 8792, 8793, 8794, 8795)) {
    try {
        $listener = [System.Net.HttpListener]::new()
        $listener.Prefixes.Add("http://127.0.0.1:$candidate/")
        $listener.Start()
        $port = $candidate
        break
    } catch {
        if ($listener) { try { $listener.Close() } catch { } }
        $listener = $null
    }
}
if (-not $listener) { throw "Could not bind any port (tried $PreferredPort, 8791-8795)." }

$url = "http://127.0.0.1:$port/"
Write-Host ""
Write-Host "==============================================" -ForegroundColor Cyan
Write-Host " TIA Portal MCP Dashboard" -ForegroundColor Cyan
Write-Host "   URL: $url" -ForegroundColor Yellow
Write-Host "   MCP server: $McpServerPath"
Write-Host "   Ctrl+C to stop." -ForegroundColor Gray
Write-Host "==============================================" -ForegroundColor Cyan
try { Start-Process $url } catch { }

$ctxTask = $listener.GetContextAsync()
try {
    while ($script:running) {
        $taskList = New-Object 'System.Collections.Generic.List[System.Threading.Tasks.Task]'
        $taskList.Add($ctxTask)
        if ($script:mcpRead) { $taskList.Add($script:mcpRead) }
        $taskArr = $taskList.ToArray()
        $idx = [System.Threading.Tasks.Task]::WaitAny($taskArr, 250)

        if ($idx -eq 0 -and $ctxTask.IsCompleted) {
            $ctx = $ctxTask.Result
            $ctxTask = $listener.GetContextAsync()
            Handle-Request $ctx
        } elseif ($idx -gt 0 -and $idx -lt $taskArr.Length -and $taskArr[$idx].IsCompleted) {
            $line = $taskArr[$idx].Result
            $script:mcpRead = $null
            On-McpLine $line
        }
        Drive-State
    }
} finally {
    try { if ($script:browse -and $script:browse.proc -and -not $script:browse.proc.HasExited) { $script:browse.proc.Kill() } } catch { }
    try { if ($script:mcpProc -and -not $script:mcpProc.HasExited) { $script:mcpProc.StandardInput.Close(); if (-not $script:mcpProc.WaitForExit(3000)) { $script:mcpProc.Kill() } } } catch { }
    try { $listener.Stop(); $listener.Close() } catch { }
    Write-Host "dashboard stopped."
}
