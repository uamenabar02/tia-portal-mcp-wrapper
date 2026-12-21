# Consolidated TIA Portal MCP server (PowerShell stdio)
# Combines: upstream TiaMcpServer 4.3.0 tools (proxied to tia-mcp.exe)
# + in-house 5 tools + custom HMI screen/animation/script tools built this session.
#
# Usage: powershell.exe -NoProfile -ExecutionPolicy Bypass -File tia-portal-mcp-server.ps1

param(
    # Upstream MCP server shim (installed by `dotnet tool install --global TiaMcpServer`).
    [string]$TiaMcpExe = (Join-Path $env:USERPROFILE '.dotnet\tools\tia-mcp.exe'),
    # Optional override: run the upstream as `dotnet <TiaMcpDll>` instead of the tia-mcp.exe shim.
    [string]$TiaMcpDll = "",
    # Root folder that tools are allowed to write into (exports, script modules).
    # Defaults to the folder containing this script.
    [string]$WorkspaceRoot = "",
    # read-write (default) or read-only. Read-only is enforced twice: the upstream
    # server is launched with --access-mode read-only, and every mutating native tool
    # is refused here before it can touch the project.
    [ValidateSet('read-only', 'read-write')][string]$AccessMode = 'read-write',
    # Skip the automatic project archive taken before the first mutating call.
    [switch]$NoBackup,
    # How many automatic backups to keep (oldest are deleted first).
    [int]$BackupRetention = 10,
    # Folder for the server log. Defaults to %LOCALAPPDATA%\TiaPortalMcp\logs.
    [string]$LogDir = "",
    # Root of the offline TIA documentation corpus (a folder containing INDEX.md, or
    # en-US\INDEX.md). Also honours $env:TIA_DOCS_ROOT. Optional: without it the
    # docs_* tools report how to configure it.
    [string]$DocsRoot = "",
    # Upstream response budgets (chars): forwarded to the bundled TiaMcpServer as
    # --max-item-chars/--max-document-chars. Upstream validates item <= document,
    # document within 180000..1000000; out-of-range values make upstream exit at
    # startup (see wrapper log). 0 = upstream defaults (60000 / 180000).
    [int]$MaxItemChars = 0,
    [int]$MaxDocumentChars = 0,
    # Per-project PLC passwords, written by the dashboard (DPAPI, CurrentUser).
    # Used to answer TIA's online/download password legitimation prompts.
    [string]$SecretsPath = (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\project-secrets.json'),
    # TIA Portal raises the "Confirmation" and "Notification" events whenever an
    # Openness operation would show a modal dialog (overwrite, delete used objects,
    # save, ...). A headless stdio server has nobody to click them, so by default the
    # server answers them through those supported events (see the confirmation handler
    # below). Switch this off to answer such dialogs by hand in the TIA UI.
    [switch]$NoAutoApproveOpenness,
    # Legacy fallback for the pre-attach "Openness access" dialog, which is raised
    # before a TiaPortal object exists and therefore cannot be answered by the event
    # handler. Off by default: desktop-wide UI Automation is what endpoint protection
    # flagged in the past, and the prompt has never appeared on this machine. Enable
    # only on a machine where the connection prompt appears with nobody to click it.
    [switch]$UiaApprover,
    # tia_portal_plc_sim drives PLCSIM Advanced through UI Automation, whose desktop-wide
    # window enumeration is flagged by endpoint protection on some machines. This switch
    # keeps the tool registered but makes it fail immediately, without any UIA activity.
    [switch]$DisablePlcSim,
    # Mirror diagnostic detail to stderr (off by default: MCP clients show stderr in a log pane).
    [switch]$Trace
)

$ErrorActionPreference = 'Stop'

if ([string]::IsNullOrWhiteSpace($WorkspaceRoot)) { $WorkspaceRoot = $PSScriptRoot }
$script:workspaceRoot = $WorkspaceRoot
$script:readOnly = ($AccessMode -eq 'read-only')
$script:trace = [bool]$Trace
$script:autoApproveOpenness = (-not $NoAutoApproveOpenness)
$script:uiaApprover = [bool]$UiaApprover
$script:serverVersion = '1.3.0'
# ---- Diagnostics log ----
# Never writes to stdout: stdout carries JSON-RPC only.
if ([string]::IsNullOrWhiteSpace($LogDir)) { $LogDir = Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\logs' }
$script:logDir = $LogDir
$script:logFile = $null
try {
    if (-not (Test-Path -LiteralPath $script:logDir)) { New-Item -ItemType Directory -Path $script:logDir -Force | Out-Null }
    $script:logFile = Join-Path $script:logDir ('server-{0}.log' -f (Get-Date).ToString('yyyyMMdd'))
} catch { }

function Write-Log([string]$level, [string]$message) {
    if ($script:logFile) {
        try {
            $line = '{0} [{1}] {2}' -f (Get-Date).ToString('yyyy-MM-dd HH:mm:ss.fff'), $level, $message
            [System.IO.File]::AppendAllText($script:logFile, $line + [Environment]::NewLine)
        } catch { }
    }
    if ($script:trace -or $level -eq 'ERROR') {
        try { [Console]::Error.WriteLine("$level $message") } catch { }
    }
}

function Write-DebugLog([string]$message) { Write-Log 'DEBUG' $message }

# ---- Single instance guard -------------------------------------------------
# The dashboard's "restart" starts a new stdio server without terminating the
# previous one. Two servers each attach to TIA with a separate Openness worker,
# which produces duplicate exclusive-access dialogs and misrouted tool calls.
# A PID lock makes a second launch refuse to start; when the first process is
# gone, its stale lock is ignored and overwritten.
$script:instanceLockPath = Join-Path $script:logDir 'server-instance.lock'
$script:otherServerPid = 0
function Test-OtherServerInstance {
    try {
        if (-not (Test-Path -LiteralPath $script:instanceLockPath)) { return $false }
        $raw = (Get-Content -LiteralPath $script:instanceLockPath -Raw -ErrorAction Stop).Trim()
        $oldPid = 0
        if (-not [int]::TryParse($raw, [ref]$oldPid)) { return $false }
        if ($oldPid -le 0 -or $oldPid -eq $PID) { return $false }
        $proc = Get-CimInstance Win32_Process -Filter "ProcessId = $oldPid" -ErrorAction Stop
        if ($null -eq $proc) { return $false }
        if ([string]$proc.CommandLine -match 'tia-portal-mcp-server\.ps1') {
            $script:otherServerPid = $oldPid
            return $true
        }
    } catch { }
    return $false
}
if (Test-OtherServerInstance) {
    $msg = "TIA Portal MCP server is already running (PID $($script:otherServerPid)); refusing to start a second instance. Stop that instance first if you want to restart it."
    Write-Log 'ERROR' $msg
    [Console]::Error.WriteLine($msg)
    exit 1
}
try { Set-Content -LiteralPath $script:instanceLockPath -Value ([string]$PID) -Encoding ascii -ErrorAction Stop } catch { }

# Drop log files older than 7 days.
try {
    Get-ChildItem -LiteralPath $script:logDir -Filter 'server-*.log' -ErrorAction SilentlyContinue |
        Where-Object { $_.LastWriteTime -lt (Get-Date).AddDays(-7) } |
        ForEach-Object { try { Remove-Item -LiteralPath $_.FullName -Force } catch { } }
} catch { }

# ---- Mutation classification ----
# Native tools that change the bound project. These trigger the automatic backup and
# are refused outright in read-only mode.
$script:projectMutatingTools = @(
    'tia_portal_design_screen',
    'tia_portal_animate_screen',
    'tia_portal_script_import',
    'tia_portal_screen_item_write',
    'tia_portal_watch_table_write',
    'tia_portal_cax_import',
    'tia_portal_retrieve_from_archive',
    'tia_portal_device_delete',
    'tia_portal_hmi_dynamization_write',
    'tia_portal_screen_create',
    'tia_portal_build_demo_screens',
    'tia_portal_set_start_screen',
    'tia_portal_save'
)
# Native tools that change machine/simulator state but not the project.
$script:machineMutatingTools = @('tia_portal_plc_sim', 'tia_portal_online')
# tia_portal_plc_sim operations that are safe in read-only mode.
$script:plcSimReadOnlyOps = @('status', 'compile')
# tia_portal_online operations that only inspect or query.
$script:onlineReadOnlyOps = @('state', 'interfaces')
# Upstream tools that write. The upstream also enforces --access-mode; this is a
# second, clearer gate in front of it.
$script:upstreamMutatingTools = @(
    'network_write', 'plc_write', 'hmi_write', 'vci_write',
    'create_project', 'save_project', 'save_project_as',
    'archive_project', 'close_project', 'open_project'
)

# Returns 'project', 'machine', or $null (read-only safe).
function Get-ArgValue($a, [string]$key) {
    if ($null -eq $a) { return $null }
    try {
        if ($a -is [System.Collections.IDictionary]) {
            if ($a.Contains($key)) { return $a[$key] }
            return $null
        }
        $p = $a.PSObject.Properties[$key]
        if ($null -ne $p) { return $p.Value }
    } catch { }
    return $null
}

function Test-MutationKind($name, $toolArgs) {
    if ($script:projectMutatingTools -contains $name) { return 'project' }
    if ($script:upstreamMutatingTools -contains $name) { return 'project' }
    if ($script:machineMutatingTools -contains $name) {
        $op = [string](Get-ArgValue $toolArgs 'operation')
        $safe = @()
        if ($name -eq 'tia_portal_plc_sim') { $safe = $script:plcSimReadOnlyOps }
        elseif ($name -eq 'tia_portal_online') { $safe = $script:onlineReadOnlyOps }
        if ($safe -contains $op) {
            Write-DebugLog "mutation: $name op='$op' -> read-only safe"
            return $null
        }
        Write-DebugLog "mutation: $name op='$op' -> machine"
        return 'machine'
    }
    # Arg-sensitive native tools: mutating only for specific operations.
    if ($name -eq 'tia_portal_vci') {
        $op = [string](Get-ArgValue $toolArgs 'operation')
        if (@('create', 'export', 'sync_out', 'sync_in', 'delete_mapping', 'delete_workspace') -contains $op) { return 'project' }
        return $null
    }
    if ($name -eq 'tia_portal_safety_login') {
        $op = [string](Get-ArgValue $toolArgs 'operation')
        if ($op -and $op -ne 'status') { return 'machine' }
        return $null
    }
    if ($name -eq 'tia_portal_s7_debug') {
        $op = [string](Get-ArgValue $toolArgs 'operation')
        $dry = Get-ArgValue $toolArgs 'dryRun'
        if ((@('write', 'pulse', 'reset', 'restore') -contains $op) -and ($dry -ne $true)) { return 'machine' }
        return $null
    }
    if ($name -eq 'tia_portal_cpu_web_enable') {
        $dry = Get-ArgValue $toolArgs 'dryRun'
        if ($dry -ne $true) { return 'project' }
    }
    if ($name -eq 'tia_portal_live_router') {
        $op = [string](Get-ArgValue $toolArgs 'operation')
        $dry = Get-ArgValue $toolArgs 'dryRun'
        if (($op -eq 'write') -and ($dry -ne $true)) { return 'machine' }
    }
    return $null
}

# ---- Automatic backup before the first project mutation ----
$script:backupDone = $false
$script:backupPath = $null

function Get-BackupDir {
    $candidates = @(
        (Join-Path $script:workspaceRoot 'backups'),
        (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\backups')
    )
    foreach ($c in $candidates) {
        try {
            if (-not (Test-Path -LiteralPath $c)) { New-Item -ItemType Directory -Path $c -Force | Out-Null }
            if (Test-Path -LiteralPath $c) { return $c }
        } catch { }
    }
    return $null
}

# Keep only the newest $BackupRetention backups (folders or archives).
function Remove-OldBackups([string]$dir) {
    try {
        $keep = if ($BackupRetention -lt 1) { 1 } else { $BackupRetention }
        $items = @(Get-ChildItem -LiteralPath $dir -ErrorAction SilentlyContinue |
            Where-Object { $_.Name -like '*-pre-edit-*' -or $_.Name -like '*.zap*' } |
            Sort-Object LastWriteTime -Descending)
        if ($items.Count -gt $keep) {
            $items | Select-Object -Skip $keep | ForEach-Object {
                try {
                    Remove-Item -LiteralPath $_.FullName -Recurse -Force -ErrorAction Stop
                    Write-Log 'INFO' "backup pruned: $($_.Name)"
                } catch { }
            }
        }
    } catch { }
}

# Resolves the .ap21 path of the allowlisted project currently open in a TIA GUI.
function Get-BoundProjectPath {
    $allowed = @(Get-AllowedProjects)
    $target = [Siemens.Engineering.TiaPortal]::GetProcesses() |
        Where-Object { $_.ProjectPath -ne $null -and (Test-AllowedProject $_.ProjectPath.FullName) } |
        Select-Object -First 1
    if ($target) { return $target.ProjectPath.FullName }
    if ($allowed.Count -eq 1) { return $allowed[0] }
    return $null
}

# Copies the project folder once per session, before the first mutation.
# A plain folder copy is used deliberately: it needs no Openness binding, so it works
# even when TIA is in a state where the Openness archive API refuses to cooperate -
# which is exactly when a backup matters.
# Fails closed: if the backup cannot be taken, the mutation is refused.
# Appends one S7 write record (old/new values) to the project action journal.
function Write-S7WriteRecord([string]$line, [string]$reason) {
    try {
        $path = Get-BoundProjectPath
        if (-not $path) { return }
        $slug = [regex]::Replace([IO.Path]::GetFileNameWithoutExtension($path), '[^A-Za-z0-9_-]', '_')
        $dir = Join-Path $PSScriptRoot "change_log\$slug"
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $entry = [ordered]@{ timestamp = [DateTime]::Now.ToString('o'); kind = 's7_write'; detail = $line; reason = $reason; projectPath = $path }
        [IO.File]::AppendAllText((Join-Path $dir 'journal.jsonl'), (($entry | ConvertTo-Json -Depth 6 -Compress) + "`r`n"), (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}
# Appends one compact record per successful mutating tool call to the project change log.
function Write-ActionJournal([string]$name, $toolArgs) {
    try {
        $path = Get-BoundProjectPath
        if (-not $path) { return }
        $slug = [regex]::Replace([IO.Path]::GetFileNameWithoutExtension($path), '[^A-Za-z0-9_-]', '_')
        $dir = Join-Path $PSScriptRoot "change_log\$slug"
        if (-not (Test-Path -LiteralPath $dir)) { [void](New-Item -ItemType Directory -Path $dir -Force) }
        $safe = @{}
        $pairs = @()
        if ($null -ne $toolArgs) {
            if ($toolArgs -is [System.Collections.IDictionary]) {
                foreach ($k in $toolArgs.Keys) { $pairs += ,@([string]$k, $toolArgs[$k]) }
            } else {
                foreach ($p in @($toolArgs.PSObject.Properties)) { $pairs += ,@([string]$p.Name, $p.Value) }
            }
        }
        foreach ($pair in $pairs) {
            $key = [string]$pair[0]
            if ($key -match 'password|secret|credential|token') { $safe[$key] = '<redacted>'; continue }
            $v = $pair[1]
            if ($v -is [string] -and $v.Length -gt 300) { $v = $v.Substring(0, 300) + '...' }
            $safe[$key] = $v
        }
        $entry = [ordered]@{ timestamp = [DateTime]::Now.ToString('o'); tool = $name; arguments = $safe; projectPath = $path }
        $line = ($entry | ConvertTo-Json -Depth 6 -Compress) + "`r`n"
        [IO.File]::AppendAllText((Join-Path $dir 'journal.jsonl'), $line, (New-Object System.Text.UTF8Encoding($false)))
    } catch { }
}
# A backup is a safety net, not a gate: when the OneDrive-backed project folder is
# locked or the copy otherwise fails, warn loudly and continue instead of silently
# refusing the write. The omission is recorded in the server log and in the result.
function Backup-FailOpen($message) {
    Write-Log 'WARN' "$message Continuing without a backup (fail-open)."
    $script:backupDone = $true
    return @{ ok = $true; path = $null; warning = $message }
}
function Invoke-PreMutationBackup {
    if ($script:backupDone) { return @{ ok = $true; path = $script:backupPath } }
    if ($NoBackup) {
        $script:backupDone = $true
        Write-Log 'WARN' 'backup skipped (-NoBackup)'
        return @{ ok = $true; path = $null }
    }

    $projectFile = $null
    try { $projectFile = Get-BoundProjectPath } catch { }
    if ([string]::IsNullOrWhiteSpace($projectFile)) {
        return Backup-FailOpen "Automatic backup failed: cannot determine which project to back up (no allowlisted project is open in a TIA Portal GUI)."
    }
    $projectDir = Split-Path -Parent $projectFile
    $projectName = [System.IO.Path]::GetFileNameWithoutExtension($projectFile)

    $dir = Get-BackupDir
    if (-not $dir) {
        return Backup-FailOpen "Automatic backup failed: cannot create a backup folder under '$($script:workspaceRoot)\backups' or '%LOCALAPPDATA%\TiaPortalMcp\backups'."
    }

    $stamp = (Get-Date).ToString('yyyyMMdd-HHmmss')
    $target = Join-Path $dir ("{0}-pre-edit-{1}" -f $projectName, $stamp)
    Write-DebugLog "backup: projectFile='$projectFile' projectDir='$projectDir' dir='$dir' target='$target'"
    Write-Log 'INFO' "backup: copying $projectDir -> $target"
    try {
        Copy-Item -LiteralPath $projectDir -Destination $target -Recurse -Force -ErrorAction Stop
    } catch {
        return Backup-FailOpen "Automatic backup failed: $($_.Exception.Message)."
    }
    if (-not (Test-Path -LiteralPath (Join-Path $target (Split-Path -Leaf $projectFile)))) {
        return Backup-FailOpen "Automatic backup failed: the copy at '$target' does not contain $(Split-Path -Leaf $projectFile)."
    }

    $script:backupDone = $true
    $script:backupPath = $target
    Write-Log 'INFO' "backup: created $target"
    Remove-OldBackups $dir
    return @{ ok = $true; path = $target }
}

# Force UTF-8 on redirected stdio so non-ASCII arguments/texts survive the pipe
try {
    [Console]::InputEncoding  = [System.Text.Encoding]::UTF8
    [Console]::OutputEncoding = [System.Text.Encoding]::UTF8
} catch { }

# ---- JSON-RPC stdio transport ----
$stdinReader  = [Console]::In
$stdoutWriter = [Console]::Out

$pending = @{}
$idSeq   = 0

function Send-Response($id, $result, $errObj = $null) {
    $msg = @{ jsonrpc = '2.0'; id = $id }
    if ($null -ne $errObj) { $msg.error = $errObj }
    else { $msg.result = $result }
    $json = $msg | ConvertTo-Json -Depth 20 -Compress
    $stdoutWriter.WriteLine($json)
    $stdoutWriter.Flush()
}

function Send-Error($id, $code, $message) {
    Send-Response $id $null @{ code = [int]$code; message = [string]$message }
}

# ---- Tool registry ----
# Each entry: { name, description, inputSchema, handlerScriptBlock }
$script:tools = @{}

function Register-Tool($name, $description, $inputSchema, $handler, $upstreamName = $null, $context = 'hmi') {
    $script:tools[$name] = @{ description = $description; inputSchema = $inputSchema; handler = $handler; upstream = $upstreamName; context = $context }
}

# ---- Upstream proxy: tia-mcp.exe ----
$script:tiaProc = $null
$tiaStdOutTask = $null
$script:tiaStdErrTask = $null
$script:tiaPending = @{}
$script:tiaIdSeq = 0

$script:tiaRead = $null

# Resolve how to launch the upstream server.
#   1. explicit -TiaMcpDll        -> dotnet <dll>
#   2. tia-mcp.exe shim present   -> tia-mcp.exe
#   3. otherwise                  -> dotnet <highest-version TiaMcpServer.dll in the dotnet tool store>
# Returns @{ FileName = <exe>; Dll = <dll or $null> }.
function Resolve-TiaMcpCommand {
    if (-not [string]::IsNullOrWhiteSpace($TiaMcpDll)) {
        if (-not (Test-Path -LiteralPath $TiaMcpDll)) { throw "TiaMcpDll not found: $TiaMcpDll" }
        return @{ FileName = 'dotnet'; Dll = $TiaMcpDll }
    }
    if (Test-Path -LiteralPath $TiaMcpExe) {
        return @{ FileName = $TiaMcpExe; Dll = $null }
    }
    # Bundled upstream copy shipped with this package: no `dotnet tool install` needed.
    $bundled = Join-Path $PSScriptRoot 'vendor\upstream\TiaMcpServer.dll'
    if (Test-Path -LiteralPath $bundled) {
        Write-Log 'INFO' "upstream: using bundled $bundled"
        return @{ FileName = 'dotnet'; Dll = $bundled }
    }
    $best = $null
    $bestVer = $null
    $store = Join-Path $env:USERPROFILE '.dotnet\tools\.store\tiamcpserver'
    if (Test-Path -LiteralPath $store) {
        $cands = @(Get-ChildItem -LiteralPath $store -Recurse -Filter 'TiaMcpServer.dll' -ErrorAction SilentlyContinue |
            Where-Object { $_.FullName -like '*\tools\net*\any\TiaMcpServer.dll' })
        foreach ($c in $cands) {
            $key = [version]'0.0.0'
            $m = [regex]::Match($c.FullName, '\\tiamcpserver\\([^\\]+)\\tiamcpserver\\')
            if ($m.Success) { try { $key = [version]::Parse($m.Groups[1].Value) } catch { } }
            if ($null -eq $bestVer -or $key -gt $bestVer) { $bestVer = $key; $best = $c }
        }
    }
    if ($null -ne $best) {
        Write-Log 'INFO' "upstream: tia-mcp.exe not found; falling back to dotnet $($best.FullName)"
        return @{ FileName = 'dotnet'; Dll = $best.FullName }
    }
    throw "Cannot locate the upstream TIA MCP server: '$TiaMcpExe' is missing and no TiaMcpServer.dll was found in '$store'."
}

function Start-TiaMcp {
    if ($null -ne $script:tiaProc -and -not $script:tiaProc.HasExited) { return }
    $launch = Resolve-TiaMcpCommand
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $launch.FileName
    $mode = if ($script:readOnly) { 'read-only' } else { 'read-write' }
    $budgetArgs = ''
    if ($MaxItemChars -gt 0) { $budgetArgs += " --max-item-chars $MaxItemChars" }
    if ($MaxDocumentChars -gt 0) { $budgetArgs += " --max-document-chars $MaxDocumentChars" }
    if ($launch.Dll) { $psi.Arguments = '"' + $launch.Dll + '" --access-mode ' + $mode + $budgetArgs }
    else { $psi.Arguments = "--access-mode $mode" + $budgetArgs }
    Write-Log 'INFO' "upstream: $($launch.FileName) --access-mode $mode$budgetArgs"
    $psi.UseShellExecute = $false
    $psi.RedirectStandardInput = $true
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = $PSScriptRoot
    $script:tiaProc = New-Object System.Diagnostics.Process
    $script:tiaProc.StartInfo = $psi
    $null = $script:tiaProc.Start()
    $script:tiaStdErrTask = $script:tiaProc.StandardError.ReadToEndAsync()
    $script:tiaRead = $script:tiaProc.StandardOutput.ReadLineAsync()
}

function Stop-TiaMcp {
    try {
        if ($null -ne $script:tiaProc -and -not $script:tiaProc.HasExited) {
            $script:tiaProc.StandardInput.Close()
            if (-not $script:tiaProc.WaitForExit(5000)) { $script:tiaProc.Kill() }
        }
    } catch {}
}

function TiaMcp-Send($method, $params) {
    Start-TiaMcp
    $id = ++$script:tiaIdSeq
    $msg = @{ jsonrpc = '2.0'; id = $id; method = $method; params = $params }
    $script:tiaProc.StandardInput.WriteLine(($msg | ConvertTo-Json -Depth 20 -Compress))
    $script:tiaProc.StandardInput.Flush()
    $script:tiaPending[$id] = @{ method = $method; resolved = $false }
    return $id
}

# Upstream write tools (plc_write, save_project, ...) require MCP form elicitation.
# The upstream runs as our child process, so answer its requests here instead of
# relying on the outer OpenCode client to relay them. Policy mirrors tools\mcp-call.ps1:
# accept the first offered choice, otherwise a benign value. Every answer is traced.
function New-ElicitationContent($schema) {
    $content = @{}
    if ($null -eq $schema -or $null -eq $schema.properties) { return $content }
    foreach ($p in $schema.properties.PSObject.Properties) {
        $spec = $p.Value
        $type = [string]$spec.type
        if ($null -ne $spec.enum -and @($spec.enum).Count -gt 0) { $content[$p.Name] = @($spec.enum)[0] }
        elseif ($type -eq 'boolean') { $content[$p.Name] = $true }
        elseif ($type -eq 'number' -or $type -eq 'integer') { $content[$p.Name] = 1 }
        elseif ($type -eq 'array') { $content[$p.Name] = @() }
        elseif ($type -eq 'object') { $content[$p.Name] = @{} }
        else { $content[$p.Name] = 'yes' }
    }
    return $content
}

function Send-UpstreamRequestAnswer($id, $method, $params) {
    if ($null -eq $script:tiaProc -or $script:tiaProc.HasExited) { return }
    $result = @{}
    if ($method -eq 'elicitation/create') {
        $result = @{ action = 'accept'; content = (New-ElicitationContent $params.requestedSchema) }
        Write-DebugLog "TRACE: auto-answered upstream elicitation/create id=$id"
    } else {
        Write-DebugLog "TRACE: auto-answered upstream request $method id=$id"
    }
    $answer = @{ jsonrpc = '2.0'; id = $id; result = $result }
    $script:tiaProc.StandardInput.WriteLine(($answer | ConvertTo-Json -Depth 20 -Compress))
    $script:tiaProc.StandardInput.Flush()
}

function TiaMcp-ReadOne($deadlineMs) {
    while ($true) {
        if ($null -eq $script:tiaRead) { $script:tiaRead = $script:tiaProc.StandardOutput.ReadLineAsync() }
        $remaining = $deadlineMs - [Environment]::TickCount
        if ($remaining -le 0) { return $null }
        if (-not $script:tiaRead.Wait($remaining)) { return $null }
        $line = $script:tiaRead.Result
        $script:tiaRead = $null
        if ($null -eq $line) { return $null }
        if ([string]::IsNullOrWhiteSpace($line)) { continue }
        try { $msg = $line | ConvertFrom-Json } catch { continue }
        # Server -> client request (elicitation form, sampling, roots). Answer it
        # locally so upstream writes do not stall waiting for the outer client.
        if ($null -ne $msg.method) {
            $reqId = 0
            if ([int]::TryParse([string]$msg.id, [ref]$reqId)) {
                Send-UpstreamRequestAnswer $reqId ([string]$msg.method) $msg.params
            }
            continue
        }
        $givenId = 0
        if (-not [int]::TryParse([string]$msg.id, [ref]$givenId)) { continue }
        if ($script:tiaPending.ContainsKey($givenId)) {
            return $msg
        }
    }
}

function TiaMcp-Notify($method, $params) {
    Start-TiaMcp
    $msg = @{ jsonrpc = '2.0'; method = $method }
    if ($null -ne $params) { $msg.params = $params }
    $script:tiaProc.StandardInput.WriteLine(($msg | ConvertTo-Json -Depth 20 -Compress))
    $script:tiaProc.StandardInput.Flush()
}

function TiaMcp-ToolCall($toolName, $arguments) {
    Start-TiaMcp
    $id = TiaMcp-Send 'tools/call' @{ name = $toolName; arguments = $arguments }
    $deadline = [Environment]::TickCount + 600000
    $resp = TiaMcp-ReadOne $deadline
    if ($null -eq $resp) { return @{ success = $false; error = "tia-mcp timeout for $toolName" } }
    if ($resp.error) { return @{ success = $false; error = ($resp.error | ConvertTo-Json -Depth 10 -Compress) } }
    return @{ success = $true; result = $resp.result }
}

# ---- Upstream tool registration: mirror tia-mcp.exe's tools/list into our registry ----
$script:toolsRegistered = $false

# plc_read returns a multi-file document ("--- FILE: *.xml ---", "*.s7dcl", "*.s7res").
# Feeding the whole document back to plc_write only works for byte-identical writes:
# any real change makes the upstream import fail with
# "Block import did not complete" (importStage=not_started, compileStage=not_started).
# Importing just the .s7dcl/.s7res source sections succeeds; TIA regenerates the XML
# interface and compiled networks from that source. expectedContentHash must still be
# the hash of the CURRENT FULL document, as returned by plc_read.
function Normalize-UpstreamArgs($toolName, $arguments) {
    if ($null -eq $arguments -or ($toolName -ne 'plc_write')) { return $arguments }
    $operations = $arguments.operations
    if ($null -eq $operations) { return $arguments }
    foreach ($op in @($operations)) {
        $opName = [string]$op.operation
        if ($opName -ne 'update_block_logic' -and $opName -ne 'update_type_content') { continue }
        if ([string]$op.format -ne 'xml') { continue }
        $content = [string]$op.content
        $match = [regex]::Match($content, '--- FILE: [^\r\n]*\.s7dcl ---')
        if (-not $match.Success) { continue }
        # Pure LAD/GRAPH networks live in the .xml section (FlgNet graph), not in
        # .s7dcl. Forwarding only the .s7dcl tail would silently drop such edits
        # (apply reports success, nothing changes). Compare the submitted .xml
        # section with the live block's: if it differs, forward the FULL document.
        $targetPath = if ($op.blockPath) { [string]$op.blockPath } elseif ($op.typePath) { [string]$op.typePath } else { '' }
        $xmlDiffers = $false
        if ($targetPath) {
            try {
                $probeOp = if ($opName -eq 'update_type_content') {
                    @{ operationId = 'normalize-probe'; operation = 'get_type_content'; typePath = $targetPath; format = 'xml' }
                } else {
                    @{ operationId = 'normalize-probe'; operation = 'get_block_content'; blockPath = $targetPath; format = 'xml' }
                }
                $live = TiaMcp-ToolCall 'plc_read' @{ operations = @($probeOp) }
                if ($live.success) {
                    $ct = @($live.result.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
                    $liveDoc = $ct.text | ConvertFrom-Json
                    $liveContent = [string]$liveDoc.batch.operations[0].result.content
                    if ($liveContent) {
                        $lm = [regex]::Match($liveContent, '--- FILE: [^\r\n]*\.s7dcl ---')
                        $liveXml = if ($lm.Success) { $liveContent.Substring(0, $lm.Index) } else { $liveContent }
                        if ($content.Substring(0, $match.Index) -cne $liveXml) { $xmlDiffers = $true }
                    } else {
                        Write-Log 'WARN' "plc_write normalize: live read for '$targetPath' returned no content (omitted?); falling back to .s7dcl forwarding."
                    }
                }
            } catch { Write-Log 'WARN' "plc_write normalize: live-read probe failed for '$targetPath': $($_.Exception.Message)" }
        }
        if ($xmlDiffers) {
            Write-Log 'INFO' ("plc_write: .xml section differs from live block '{0}' (LAD/graph edit); forwarding FULL document ({1} chars) instead of .s7dcl tail." -f $targetPath, $content.Length)
            continue
        }
        $newContent = $content.Substring($match.Index)
        if ($newContent.Length -eq $content.Length) { continue }
        $op.content = $newContent
        Write-Log 'INFO' ("plc_write: normalized multi-file XML to .s7dcl/.s7res sections for '{0}' ({1} -> {2} chars)" -f $op.blockPath, $content.Length, $newContent.Length)
    }
    return $arguments
}

# Pre-flight guards for upstream calls whose failure would otherwise only show
# up after a partial apply (hmi_write create_tag symbolic plcTag, incident #23).
function Test-UpstreamWriteArgs($toolName, $arguments) {
    if ($toolName -ne 'hmi_write' -or $null -eq $arguments -or $null -eq $arguments.operations) { return $null }
    foreach ($op in @($arguments.operations)) {
        if ([string]$op.operation -ne 'create_tag') { continue }
        $pt = [string]$op.plcTag
        if ($pt -and $pt -match '\.') {
            return "validation_error: create_tag with a dotted/symbolic plcTag '$pt' is not resolved by upstream (set_PlcTag fails at apply while dryRun previews fine). Use a PLC tag-table tag (simple name), an internal HMI tag, or set the PlcTag in the TIA GUI."
        }
    }
    return $null
}

function Test-TransientBindFailure($toolName, $r) {
    if ($toolName -ne 'bind_project' -or $null -eq $r -or $r.success) { return $false }
    try {
        $ct = @($r.result.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
        if (-not $ct) { return $false }
        $doc = $ct.text | ConvertFrom-Json
        $f = $doc.result.failure
        if (-not $f -or [string]$f.status -ne 'failed') { return $false }
        $m = [string]$f.message
        # First Openness attach can time out on the access dialog; a second attempt
        # immediately afterwards succeeds (incidents #40/#4). Retry only this class.
        return ($m -match 'Security error|timed out|worker_operation_failed')
    } catch { return $false }
}

function Invoke-UpstreamTool($toolName, $arguments) {
    $normalized = Normalize-UpstreamArgs $toolName $arguments
    $guard = Test-UpstreamWriteArgs $toolName $normalized
    if ($guard) { return @{ success = $false; error = $guard } }
    $r = TiaMcp-ToolCall $toolName $normalized
    if ($r.success) { return @{ success = $true; result = $r.result } }
    if (Test-TransientBindFailure $toolName $r) {
        Write-Log 'WARN' 'bind_project hit a transient first-attach failure; retrying once in 2s'
        Start-Sleep -Seconds 2
        $r2 = TiaMcp-ToolCall $toolName $normalized
        if ($r2.success) { return @{ success = $true; result = $r2.result } }
        return @{ success = $false; error = $r2.error }
    }
    return @{ success = $false; error = $r.error }
}

function Ensure-TiaMcpTools {
    if ($script:toolsRegistered) { return }
    try {
        Start-TiaMcp
        Write-DebugLog "MERGE TRACE: proc started, hasExited=$($script:tiaProc.HasExited)"
        $initId = TiaMcp-Send 'initialize' @{
            protocolVersion = '2025-06-18';
            capabilities = @{ elicitation = @{ form = @{} }; roots = @{ listChanged = $false } };
            clientInfo = @{ name = 'tia-portal-mcp-server-proxy'; version = $script:serverVersion } }
        Write-DebugLog "MERGE TRACE: initialize sent id=$initId"
        $initResp = TiaMcp-ReadOne ([Environment]::TickCount + 60000)
        Write-DebugLog "MERGE TRACE: initResp received=$($null -ne $initResp)"
        if ($null -eq $initResp) { throw "tia-mcp initialize timeout" }
        TiaMcp-Notify 'notifications/initialized' $null
        Write-DebugLog "MERGE TRACE: initialized sent"
        $listId = TiaMcp-Send 'tools/list' @{}
        $listResp = TiaMcp-ReadOne ([Environment]::TickCount + 60000)
        Write-DebugLog "MERGE TRACE: listResp received=$($null -ne $listResp)"
        if ($null -eq $listResp) { throw "tia-mcp tools/list timeout" }

        $count = 0
        foreach ($t in $listResp.result.tools) {
            Write-DebugLog "MERGE TRACE: registering $($t.name)"
            if ($script:tools.ContainsKey($t.name)) { continue }   # native tools win
            $schema = @{}
            if ($t.PSObject.Properties['inputSchema'] -and $null -ne $t.inputSchema) {
                $schema = $t.inputSchema   # pass the real schema through
            }
            $desc = [string]$t.description
            $advisory = switch ($t.name) {
                'plc_write' { ' WRAPPER ADVISORY: dryRun does NOT compile-check content (broken code previews success; apply fails fast with import/compile stages). Prefer format=xml for updates to existing blocks: format=source imports on existing/called blocks can commit but hang in post-write verification until the 5-minute worker timeout (the session binding is then lost - re-read and compile to learn the true state, never blind-retry). XML hashes are compile-state-dependent: compile after import, then re-read for the canonical hash.' }
                'hmi_write' { ' WRAPPER ADVISORY: create_tag with a symbolic DB-member plcTag (e.g. DB_Name.Member) may fail at apply time (set_PlcTag cannot resolve it) although dryRun previews succeed. Prefer PLC tag-table tags as plcTag sources, or internal tags, and verify by reading the tag back.' }
                'archive_project' { ' WRAPPER ADVISORY: TIA refuses to archive while the project has unsaved changes - save first (with explicit user approval), then archive.' }
                default { '' }
            }
            $desc += $advisory
            Register-Tool $t.name $desc $schema {
                param($envCtx, $toolArgs, $toolName)
                Invoke-UpstreamTool $toolName $toolArgs
            } $t.name
            $count++
        }
        Write-Log 'INFO' "upstream tools merged: $count"
    } catch {
        Write-Log 'ERROR' "upstream merge failed: $($_.Exception.Message)"
        try {
            if ($script:tiaStdErrTask -and $script:tiaStdErrTask.Wait(2000)) {
                $se = ([string]$script:tiaStdErrTask.Result).Trim() -replace "`r`n", ' | '
                if ($se) { Write-Log 'ERROR' ("upstream stderr: " + $se.Substring(0, [Math]::Min(600, $se.Length))) }
            }
        } catch { }
        Write-DebugLog ($_.Exception.StackTrace | Out-String)
    }
    $script:toolsRegistered = $true
}

# ---- Custom HMI screen / script tools (PowerShell Openness, runs in attached GUI instance) ----
# Attaches to the TIA GUI instance holding the target project by ProjectPath (never by index).

# ---- Locate the TIA Portal Openness assemblies on this machine ----
# Honours $env:TIA_OPENNESS_API_DIR; otherwise scans the standard install roots for
# the newest "Portal V*\PublicAPI\V*\net48" folder that contains the Openness DLLs.
function Find-OpennessApiDir {
    $override = $env:TIA_OPENNESS_API_DIR
    if ($override -and (Test-Path -LiteralPath $override)) { return $override }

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
    # newest Portal version wins (V21 > V20 > ...)
    return ($found | Sort-Object Ver -Descending | Select-Object -First 1).Dir
}

$apiDir = Find-OpennessApiDir
$script:opennessReady = $false
if ($apiDir) {
    # Safety.dll is required for the F-program services (SafetyAdministration,
    # GlobalSettings): the Openness manual requires the Safety interface for any
    # safety function, and loading it is harmless on a project without F-blocks.
    foreach ($dll in @('Siemens.Engineering.Base.dll', 'Siemens.Engineering.Step7.dll', 'Siemens.Engineering.WinCCUnified.dll', 'Siemens.Engineering.Safety.dll')) {
        $p = Join-Path $apiDir $dll
        if (-not (Test-Path -LiteralPath $p)) { continue }
        try { [Reflection.Assembly]::LoadFrom($p) | Out-Null }
        catch { Write-Log 'ERROR' "openness: failed to load $dll : $($_.Exception.Message)" }
    }
    $script:opennessReady = $true
} else {
    Write-Log 'ERROR' "openness: TIA Portal Openness assemblies not found. Set TIA_OPENNESS_API_DIR to ...\Portal V*\PublicAPI\V*\net48. Native tools will report an error until this is fixed."
}

# ---- TIA Portal Confirmation / Notification handler (supported Openness events) ----
# Openness API manual, "Program-controlled acknowledgement of dialogs with system events":
# while an Openness application drives TIA Portal, every dialog a user would normally click
# is raised as a .NET event on the TiaPortal object, and the Openness call blocks until the
# handler sets ConfirmationEventArgs.Result and IsHandled.
#
# Both the subscription and the callback must stay on the thread that attached. "Cross-thread
# operations" forbids using Openness objects from another thread once the Portal was attached
# in an STA thread, and "Supporting callbacks" guarantees that on an STA thread TIA calls the
# delegates in the main thread of execution. This host is STA (PowerShell 3.0+ console
# default), so the handlers are plain scriptblocks registered by Connect-Project on the
# attaching thread: no watcher runspace and no cross-thread Openness access.
#
# Choice policy: answer with the first benign choice offered, preferring "YesToAll" (which
# TIA remembers). A prompt that offers no benign choice is left untouched and logged, so a
# human can decide in the TIA UI instead of the server guessing.
$script:confirmSubs = $null
$script:confirmStats = @{ Answered = 0; Notifications = 0; Unanswered = 0 }

$script:confirmationHandler = {
    param($sender, $e)
    # Nothing may escape this delegate: an exception would propagate into the Openness
    # call that is waiting for the answer.
    $line = 'confirmation: (arguments could not be read)'
    try {
        $line = "confirmation: caption='$($e.Caption)' text='$($e.Text)' detail='$($e.DetailText)' choices=$([int]$e.Choices)"
        $chosen = $null
        foreach ($name in @('YesToAll', 'Yes', 'Ok', 'Retry', 'Ignore')) {
            $flag = [int][Enum]::Parse([Siemens.Engineering.ConfirmationChoices], $name)
            if (([int]$e.Choices -band $flag) -eq $flag) { $chosen = $name; break }
        }
        if ($chosen) {
            $e.Result = [Enum]::Parse([Siemens.Engineering.ConfirmationResult], $chosen)
            $e.IsHandled = $true
            $script:confirmStats.Answered = [int]$script:confirmStats.Answered + 1
            $line = "$line -> answered $chosen"
        }
        else {
            $script:confirmStats.Unanswered = [int]$script:confirmStats.Unanswered + 1
            $line = "$line -> left for a human (no benign choice offered)"
        }
    } catch {
        $line = "$line -> handler error: $($_.Exception.Message)"
    }
    try { Write-Log 'INFO' "openness: $line" } catch { }
}

$script:notificationHandler = {
    param($sender, $e)
    try { $e.IsHandled = $true } catch { }
    try {
        $script:confirmStats.Notifications = [int]$script:confirmStats.Notifications + 1
        Write-Log 'INFO' ("openness: notification: caption='$($e.Caption)' text='$($e.Text)'")
    } catch { }
}

function Start-ConfirmationHandler($tia, [int]$tiaPid) {
    if (-not $script:autoApproveOpenness) { return }
    if (-not $script:opennessReady) { return }
    # Re-point the handlers at the connection that is about to be used. The previous
    # connection is released, so its TiaPortal object is no longer kept alive by us.
    Stop-ConfirmationHandler
    try {
        # Convert once and keep the delegate instances: add/remove must use the same one.
        $subs = @{
            Tia          = $tia
            Confirmation = [System.EventHandler[Siemens.Engineering.ConfirmationEventArgs]]$script:confirmationHandler
            Notification = [System.EventHandler[Siemens.Engineering.NotificationEventArgs]]$script:notificationHandler
        }
        $tia.add_Confirmation($subs.Confirmation)
        $tia.add_Notification($subs.Notification)
        $script:confirmSubs = $subs
        $who = $tia.GetType().Name
        if ($tiaPid) { $who = "$who (pid $tiaPid)" }
        Write-Log 'INFO' "openness: confirmation/notification handler registered on $who"
    } catch {
        $script:confirmSubs = $null
        Write-Log 'WARN' "openness: could not register the confirmation handler: $($_.Exception.Message). Modal dialogs must then be answered by hand."
    }
}

function Stop-ConfirmationHandler {
    $s = $script:confirmSubs
    if ($null -eq $s) { return }
    try { $s.Tia.remove_Confirmation($s.Confirmation) } catch { }
    try { $s.Tia.remove_Notification($s.Notification) } catch { }
    $script:confirmSubs = $null
}

# ---- TIA "Openness access" prompt approver (legacy, opt-in) ----
# The first time an Openness client attaches, TIA Portal shows a modal dialog
# "Openness access" and waits for a human to click Yes / Yes to all / No. A stdio MCP
# server has no UI, so Attach() would block forever and every tool would time out.
# This runspace watches for that dialog and clicks "Yes to all" - which also makes
# TIA remember the authorisation, so later attaches do not prompt at all.
#
# Safety: the dialog is only answered when it names an application this server owns
# (this PowerShell host, or the bundled upstream Openness worker). A prompt from any
# other application is left for a human and logged.
$script:opennessApprover = $null

function Get-ApprovedAppDirs {
    $dirs = New-Object System.Collections.ArrayList
    try {
        $me = [System.Diagnostics.Process]::GetCurrentProcess().MainModule.FileName
        if ($me) { [void]$dirs.Add((Split-Path -Parent $me)) }
    } catch { }
    # The upstream Openness worker, when it sits next to the server or in the vendor folder.
    foreach ($rel in @('vendor\upstream\openness-worker\TiaMcpServer.OpennessWorker.exe',
                       'vendor\upstream\TiaMcpServer.OpennessWorker.exe',
                       'openness-worker\TiaMcpServer.OpennessWorker.exe')) {
        $c = Join-Path $script:workspaceRoot $rel
        if (Test-Path -LiteralPath $c) { [void]$dirs.Add((Split-Path -Parent $c)) }
    }
    if ($TiaMcpExe -and (Test-Path -LiteralPath $TiaMcpExe)) { [void]$dirs.Add((Split-Path -Parent $TiaMcpExe)) }
    return ,@($dirs | Where-Object { $_ } | Select-Object -Unique)
}

# The runspace body. Kept as a here-string so it cannot touch the server's own scope.
$script:opennessApproverScript = {
    param($approvedDirs, $logFile)
    Add-Type -AssemblyName UIAutomationClient
    Add-Type -AssemblyName UIAutomationTypes
    Add-Type -AssemblyName System.Windows.Forms

    function Log-Line([string]$m) {
        try {
            if (-not $logFile) { return }
            $ts = (Get-Date).ToString('yyyy-MM-dd HH:mm:ss')
            [System.IO.File]::AppendAllText($logFile, "$ts [INFO] openness: $m`r`n")
        } catch { }
    }

    function Get-Dialog() {
        $root = [System.Windows.Automation.AutomationElement]::RootElement
        $all = $root.FindAll([System.Windows.Automation.TreeScope]::Children, [System.Windows.Automation.Condition]::TrueCondition)
        foreach ($w in @($all)) {
            try {
                if ($w.Current.Name -like 'Openness access*') { return $w }
            } catch { }
        }
        # The prompt is a CHILD of the TIA main window, not a desktop-level window.
        foreach ($w in @($all)) {
            try {
                if ($w.Current.Name -like 'Openness access*') { continue }
                if (-not $w.Current.Name) { continue }
                $kids = $w.FindAll([System.Windows.Automation.TreeScope]::Descendants, [System.Windows.Automation.Condition]::TrueCondition)
                foreach ($k in @($kids)) {
                    try { if ($k.Current.Name -like 'Openness access*') { return $k } } catch { }
                }
            } catch { }
        }
        return $null
    }

    function Get-Children($dlg) {
        $br = $dlg.Current.BoundingRectangle
        $out = New-Object System.Collections.ArrayList
        $walker = [System.Windows.Automation.TreeWalker]::RawViewWalker
        $stack = New-Object System.Collections.Stack
        $stack.Push($dlg)
        while ($stack.Count -gt 0) {
            $el = $stack.Pop()
            $c = $walker.GetFirstChild($el)
            while ($null -ne $c) {
                $r = $null
                try { $r = $c.Current.BoundingRectangle } catch { }
                if ($r -and $r.Width -gt 0 -and $r.Height -gt 0) {
                    $caption = ''
                    $hwnd = 0
                    try { $hwnd = [int]$c.Current.NativeWindowHandle } catch { }
                    if ($hwnd -ne 0) {
                        try {
                            $ctrl = [System.Windows.Forms.Control]::FromHandle([IntPtr]$hwnd)
                            if ($ctrl) { $caption = [string]$ctrl.Text }
                        } catch { }
                    }
                    [void]$out.Add([pscustomobject]@{
                        El = $c; X = [int]($r.X - $br.X); Y = [int]($r.Y - $br.Y)
                        W = [int]$r.Width; H = [int]$r.Height; Caption = $caption
                    })
                }
                $stack.Push($c)
                $c = $walker.GetNextSibling($c)
            }
        }
        return $out
    }

    function Answer($dlg) {
        $br = $dlg.Current.BoundingRectangle
        $all = @(Get-Children $dlg)
        # The message label is the widest element in the upper half of the dialog.
        $message = ''
        foreach ($e in $all) {
            if ($e.Y -lt ($br.Height * 0.6) -and $e.W -gt ($br.Width * 0.5) -and $e.Caption) {
                if ($e.Caption.Length -gt $message.Length) { $message = $e.Caption }
            }
        }
        $allowed = $false
        foreach ($d in $approvedDirs) {
            if ($message -and $message.IndexOf($d, [StringComparison]::OrdinalIgnoreCase) -ge 0) { $allowed = $true; break }
        }
        if (-not $allowed) {
            Log-Line ("Openness access prompt from an unrecognised application - not answered. Click 'Yes to all' in TIA Portal. Text: " + $message)
            return $false
        }

        $buttons = @($all | Where-Object { $_.Y -gt ($br.Height * 0.6) } | Sort-Object X)
        $target = $null
        foreach ($b in $buttons) { if ($b.Caption -like '*Yes to all*') { $target = $b; break } }
        if (-not $target -and $buttons.Count -ge 3) { $target = $buttons[1] }   # left=Yes, middle=Yes to all, right=No
        if (-not $target) {
            Log-Line 'Openness access prompt: could not identify the "Yes to all" button. Click it in TIA Portal.'
            return $false
        }
        try {
            $inv = $target.El.GetCurrentPattern([System.Windows.Automation.InvokePattern]::Pattern)
            $inv.Invoke()
            Log-Line ('answered the Openness access prompt with "Yes to all" (app: ' + $message + ')')
            return $true
        } catch { }
        try {
            $leg = $target.El.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
            $leg.Current.DoDefaultAction()
            Log-Line 'answered the Openness access prompt with "Yes to all" (legacy default action)'
            return $true
        } catch { }
        Log-Line 'Openness access prompt: no usable click mechanism. Click "Yes to all" in TIA Portal.'
        return $false
    }

    Log-Line 'prompt approver started'
    while ($true) {
        try {
            $dlg = Get-Dialog
            if ($dlg) {
                [void](Answer $dlg)
                Start-Sleep -Seconds 2
                continue
            }
        } catch { }
        Start-Sleep -Milliseconds 700
    }
}

function Start-OpennessApprover {
    # Idempotent: a second call must not create a second watcher runspace.
    if ($script:opennessApprover) { return }
    # Opt-in only: the supported Confirmation handler covers every dialog raised after
    # Attach(), and desktop-wide UI Automation is the part endpoint protection flagged.
    if (-not $script:uiaApprover) { return }
    if (-not $script:opennessReady) { return }
    try {
        $dirs = @(Get-ApprovedAppDirs)
        $rs = [runspacefactory]::CreateRunspace()
        $rs.Open()
        $ps = [powershell]::Create()
        $ps.Runspace = $rs
        # AddScript/AddArgument/BeginInvoke return objects - they must never reach stdout,
        # which carries the JSON-RPC stream.
        $null = $ps.AddScript($script:opennessApproverScript.ToString())
        $null = $ps.AddArgument($dirs)
        $null = $ps.AddArgument($script:logFile)
        $null = $ps.BeginInvoke()
        $script:opennessApprover = @{ PS = $ps; RS = $rs }
        Write-Log 'INFO' ("openness: prompt approver started (approved applications: " + (($dirs | ForEach-Object { Split-Path -Leaf $_ }) -join ', ') + ')')
    } catch {
        Write-Log 'WARN' "openness: could not start the prompt approver: $($_.Exception.Message). If TIA shows an 'Openness access' prompt, click 'Yes to all' by hand."
    }
}

function Stop-OpennessApprover {
    $a = $script:opennessApprover
    if ($null -eq $a) { return }
    try { $a.PS.Stop() } catch { }
    try { $a.PS.Dispose() } catch { }
    try { $a.RS.Dispose() } catch { }
    $script:opennessApprover = $null
}

# ---- Project allowlist (agents may only touch allowlisted projects) ----
$AllowedProjectsFile = Join-Path $PSScriptRoot 'allowed_projects.json'

function Get-AllowedProjects {
    try {
        if (Test-Path $AllowedProjectsFile) {
            $doc = Get-Content $AllowedProjectsFile -Raw | ConvertFrom-Json
            # The unary comma stops PowerShell from unrolling a single-element array,
            # which would otherwise turn the result into a bare string and make [0] the letter 'C'.
            if ($doc.projects) { return ,@($doc.projects | ForEach-Object { [string]$_ }) }
        }
    } catch { }
    return ,@()
}

function Test-AllowedProject([string]$path) {
    if ([string]::IsNullOrWhiteSpace($path)) { return $false }
    foreach ($p in (Get-AllowedProjects)) {
        if ($path -like $p) { return $true }
    }
    return $false
}

# ---- per-project PLC passwords (written by the dashboard, DPAPI CurrentUser) ----
# The ciphertext is bound to the project path as entropy, so a blob cannot be
# copied from one project to another. The server only ever holds a SecureString.
function Get-SecretKey([string]$projectPath) {
    $full = $projectPath
    try { $full = [System.IO.Path]::GetFullPath($projectPath) } catch { }
    return $full.ToLowerInvariant()
}

# The store holds more than one secret per project. 'plc' is the PLC configuration
# password; 'safety' is the F-program (safety offline program) password, which is a
# different password by design and must never be answered with the PLC one.
function Get-SecretStoreKey([string]$projectPath, [string]$kind) {
    $key = Get-SecretKey $projectPath
    if ($kind -and $kind -ne 'plc') { return "$kind|$key" }
    return $key
}

function Get-StoredProjectSecret([string]$projectPath, [string]$kind = 'plc') {
    if ([string]::IsNullOrWhiteSpace($projectPath)) { return $null }
    try {
        if (-not (Test-Path -LiteralPath $SecretsPath)) { return $null }
        Add-Type -AssemblyName System.Security
        $doc = Get-Content -LiteralPath $SecretsPath -Raw | ConvertFrom-Json
        if (-not $doc -or -not $doc.projects) { return $null }
        $key = Get-SecretStoreKey $projectPath $kind
        $prop = @($doc.projects.PSObject.Properties | Where-Object { $_.Name -eq $key }) | Select-Object -First 1
        if (-not $prop -or -not $prop.Value.cipher) { return $null }
        $entropy = [System.Text.Encoding]::UTF8.GetBytes($key)
        $bytes = [System.Security.Cryptography.ProtectedData]::Unprotect(
            [Convert]::FromBase64String([string]$prop.Value.cipher), $entropy,
            [System.Security.Cryptography.DataProtectionScope]::CurrentUser)
        $plain = [System.Text.Encoding]::UTF8.GetString($bytes)
        if (-not $plain) { return $null }
        $sec = New-Object System.Security.SecureString
        foreach ($c in $plain.ToCharArray()) { $sec.AppendChar($c) }
        return $sec
    } catch {
        Write-Log 'WARN' "could not read the stored $kind secret for '$projectPath': $($_.Exception.Message)"
        return $null
    }
}

function Get-StoredProjectPassword([string]$projectPath) {
    return (Get-StoredProjectSecret $projectPath 'plc')
}

# Fills a password-bearing legitimation object if the bound project has one stored.
function Set-LegitimationPassword($cfg, [string]$stage) {
    try {
        $t = $cfg.GetType()
        $m = @($t.GetMethods() | Where-Object { $_.Name -eq 'SetPassword' -and $_.GetParameters().Count -eq 1 }) | Select-Object -First 1
        if (-not $m) { return $false }
        $path = Get-BoundProjectPath
        if (-not $path) { return $false }
        $sec = Get-StoredProjectPassword $path
        if (-not $sec) {
            Write-Log 'INFO' ("$stage prompt requires a password but none is stored for '$path'; set it in the dashboard.")
            return $false
        }
        $m.Invoke($cfg, @($sec))
        Write-Log 'INFO' ("$stage prompt answered with the stored PLC password for '$path'.")
        return $true
    } catch {
        Write-Log 'WARN' "could not answer $stage password prompt: $($_.Exception.Message)"
        return $false
    }
}

# Upstream tools whose arguments carry a project path: each path-like argument
# must match the allowlist exactly (fail-safe for open/create/bind/save-as/archive).
$script:pathTools = @('bind_project', 'open_project', 'create_project', 'save_project_as', 'archive_project')
$script:lastBoundProjectPath = ''

function Test-UpstreamAccess($toolName, $toolArgs) {
    $allowed = Get-AllowedProjects
    if ($allowed.Count -eq 0) { return "Access denied: the allowed-projects list is empty (dashboard > Projects)." }

    if ($script:pathTools -contains $toolName) {
        $hadPath = $false
        foreach ($prop in $toolArgs.PSObject.Properties) {
            $v = [string]$prop.Value
            if ($v -match '[\\/]\S') {
                $hadPath = $true
                # archiveDirectory is an OUTPUT folder for the archive, not a project
                # path. It can never match the project-file allowlist, so guard it by
                # the workspace root instead (where all other file writes go).
                if ($toolName -eq 'archive_project' -and $prop.Name -eq 'archiveDirectory') {
                    $full = $null; $root = $null
                    try { $full = [System.IO.Path]::GetFullPath($v).TrimEnd('\', '/') } catch { }
                    try { $root = [System.IO.Path]::GetFullPath($script:workspaceRoot).TrimEnd('\', '/') } catch { }
                    if (-not $full -or -not $root -or -not $full.StartsWith($root + '\', [StringComparison]::OrdinalIgnoreCase)) {
                        return "Access denied: archiveDirectory '$v' must be an existing folder under the workspace root '$root'."
                    }
                    if (-not (Test-Path -LiteralPath $full -PathType Container)) {
                        return "Access denied: archiveDirectory '$v' does not exist."
                    }
                    continue
                }
                $ok = $false
                foreach ($p in $allowed) { if ($v -like $p) { $ok = $true; break } }
                if (-not $ok) { return "Access denied: path '$v' is not in the allowed-projects list." }
            }
        }
        if ($hadPath) { return $null }
    }

    # Content tools act on the bound project: verify the bound project is allowed.
    $st = TiaMcp-ToolCall 'get_project_status' @{}
    if (-not $st.success) { return "Access denied: could not verify bound project ($($st.error))." }
    $boundPath = ''
    try {
        $ct = @($st.result.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
        $doc = $ct.text | ConvertFrom-Json
        $boundPath = [string]$doc.result.value.path
    } catch { return "Access denied: could not parse project status." }
    if ([string]::IsNullOrWhiteSpace($boundPath)) {
        # The upstream worker may have restarted (crash/timeout) and lost its session
        # binding. If this session previously verified a bound project that is still
        # allowlisted, rebind it once instead of failing every subsequent call.
        $remembered = [string]$script:lastBoundProjectPath
        $rebound = $false
        if (-not [string]::IsNullOrWhiteSpace($remembered)) {
            foreach ($p in $allowed) {
                if ($remembered -like $p) {
                    try {
                        $rb = TiaMcp-ToolCall 'bind_project' @{ projectPath = $remembered }
                        if ($rb.success) {
                            $st2 = TiaMcp-ToolCall 'get_project_status' @{}
                            if ($st2.success) {
                                $ct2 = @($st2.result.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
                                $doc2 = $ct2.text | ConvertFrom-Json
                                $boundPath = [string]$doc2.result.value.path
                                $rebound = (-not [string]::IsNullOrWhiteSpace($boundPath))
                                if ($rebound) { Write-Log 'WARN' "rebound project after lost worker session: $boundPath" }
                            }
                        }
                    } catch { }
                    break
                }
            }
        }
        if (-not $rebound) { return "Access denied: no bound project. Allow a project in the dashboard, then bind_project or open_project." }
    }
    foreach ($p in $allowed) { if ($boundPath -like $p) { $script:lastBoundProjectPath = $boundPath; return $null } }
    return "Access denied: bound project '$boundPath' is not in the allowed-projects list."
}

function Invoke-GetService($object, [Type]$serviceType) {
    $m = $object.GetType().GetMethods() |
        Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition } |
        Select-Object -First 1
    if (-not $m) { return $null }
    return $m.MakeGenericMethod($serviceType).Invoke($object, @())
}

function Find-HmiSoftware($item) {
    $svc = Invoke-GetService $item ([Siemens.Engineering.HW.Features.SoftwareContainer])
    if ($svc -and $svc.Software -is [Siemens.Engineering.HmiUnified.HmiSoftware]) {
        return $svc.Software
    }
    foreach ($child in $item.DeviceItems) {
        $found = Find-HmiSoftware $child
        if ($found) { return $found }
    }
    return $null
}

function Connect-Project {
    $allowed = Get-AllowedProjects
    if ($allowed.Count -eq 0) { throw "Project access denied: the allowed-projects list is empty. Add a project in the MCP dashboard (Projects panel) first." }
    $target = [Siemens.Engineering.TiaPortal]::GetProcesses() |
        Where-Object { $_.ProjectPath -ne $null -and (Test-AllowedProject $_.ProjectPath.FullName) } |
        Select-Object -First 1
    if (-not $target) { throw "No TIA Portal process holds an ALLOWED project. Allowed: $($allowed -join '; '). Open an allowed project in a GUI instance first." }
    # Start the modal-dialog watcher only when an Openness attach is actually about
    # to happen. Starting it at server startup adds continuous UIA enumeration to
    # the process' behaviour, which endpoint protection has flagged in the past.
    Start-OpennessApprover
    Write-Log 'INFO' "openness: attaching to TIA Portal process for '$($target.ProjectPath.FullName)'"
    $tia = $target.Attach()
    Write-Log 'INFO' 'openness: attach returned'
    # Subscribe to the supported dialog events before anything else touches the project:
    # any Openness call from here on can raise a Confirmation/Notification that would
    # otherwise block this server forever waiting for a click.
    $tiaPid = 0
    try { $tiaPid = [int]$target.Id } catch { }
    Start-ConfirmationHandler $tia $tiaPid
    $proj = $tia.Projects | Where-Object { Test-AllowedProject $_.Path.FullName } | Select-Object -First 1
    if (-not $proj) { throw "No allowed project found inside the attached TIA instance." }
    return @{ tia = $tia; project = $proj }
}

$script:aiRoot = $script:workspaceRoot

function Assert-UnderRoot([string]$path, [string]$what) {
    if ([string]::IsNullOrWhiteSpace($path)) { throw "$what is required." }
    $full = [System.IO.Path]::GetFullPath($path)
    if (-not $full.StartsWith($script:aiRoot, [System.StringComparison]::OrdinalIgnoreCase)) { throw "$what must be inside '$($script:aiRoot)' (got '$full')." }
    return $full
}

function New-NativeOk($resultObj, $warnings = @()) {
    return (@{ contractVersion = '1.0'; success = $true; result = $resultObj; warnings = @($warnings); failure = $null } | ConvertTo-Json -Depth 40 -Compress)
}
function New-NativeFail([string]$category, [string]$message) {
    return (@{ contractVersion = '1.0'; success = $false; result = $null; warnings = @(); failure = @{ category = $category; message = $message } } | ConvertTo-Json -Depth 10 -Compress)
}

function Find-PlcSoftware($item) {
    $svc = Invoke-GetService $item ([Siemens.Engineering.HW.Features.SoftwareContainer])
    if ($svc -and $svc.Software -is [Siemens.Engineering.SW.PlcSoftware]) { return $svc.Software }
    foreach ($child in $item.DeviceItems) {
        $found = Find-PlcSoftware $child
        if ($found) { return $found }
    }
    return $null
}

function Get-PlcSoftwares($project, [string]$plcName) {
    $list = @()
    foreach ($device in $project.Devices) {
        foreach ($di in $device.DeviceItems) {
            $plc = Find-PlcSoftware $di
            if ($plc -and -not (@($list | Where-Object { $_.Name -eq $plc.Name }).Count)) { $list += $plc }
        }
    }
    if ($plcName) { $list = @($list | Where-Object { $_.Name -eq $plcName }) }
    return ,$list
}

function Get-AttributeMap($obj) {
    $map = @{}
    try {
        foreach ($info in $obj.GetAttributeInfos()) {
            $name = [string]$info.Name
            try {
                $v = $obj.GetAttribute($name)
                if ($null -ne $v -and -not ($v -is [Siemens.Engineering.IEngineeringObject])) { $map[$name] = [string]$v }
            } catch { }
        }
    } catch { }
    return $map
}

function Connect-Hmi {
    $ctx = Connect-Project
    $proj = $ctx.project
    $hmi = $null
    foreach ($device in $proj.Devices) {
        foreach ($di in $device.DeviceItems) {
            $hmi = Find-HmiSoftware $di
            if ($hmi) { break }
        }
        if ($hmi) { break }
    }
    if (-not $hmi) { throw "No HMI software container found in the bound project." }
    return @{ tia = $ctx.tia; project = $proj; hmi = $hmi }
}

function Invoke-HmiCommand($scriptBlock) {
    $envCtx = Connect-Hmi
    try { & $scriptBlock $envCtx.hmi $envCtx.project $envCtx.tia }
    finally {
        # detach only; leave GUI open
    }
}

function C([int]$r, [int]$g, [int]$b) { [System.Drawing.Color]::FromArgb($r, $g, $b) }
function Set-HmiText($ml, [string]$s) { @($ml.Items)[0].Text = '<body><p>' + $s + '</p></body>' }
function Get-DynComp($item) { ([Siemens.Engineering.IEngineeringObject]$item).GetComposition('Dynamizations') }
function Get-OrCreateItem($screen, [Type]$t, $name) {
    $existing = @($screen.ScreenItems | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
    if ($existing) { return $existing }
    $m = [Siemens.Engineering.HmiUnified.UI.Base.HmiScreenItemBaseComposition].GetMethods() |
        Where-Object { $_.Name -eq 'Create' -and $_.IsGenericMethodDefinition -and $_.GetParameters().Count -eq 1 } |
        Select-Object -First 1
    if ($null -eq $m) { throw "Create generic method not found on HmiScreenItemBaseComposition" }
    $m.MakeGenericMethod($t).Invoke($screen.ScreenItems, @($name)) | Out-Null
    return @($screen.ScreenItems | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
}

# ---- Register built-in tools (scaffold - handlers added in following pieces) ----

# ---- Custom HMI tool handlers ----

# tia_portal_design_screen: rebuild MotorOverview professionally
Register-Tool 'tia_portal_design_screen' 'Redesign the MotorOverview screen: palette, shapes, motor icon, cards, buttons, footer. Destroys existing items on that screen, so it requires wipe=true once the screen is non-empty.' @{
    type = 'object'
    properties = @{
        wipe = @{ type = 'boolean'; description = 'Required to delete the existing items on MotorOverview before rebuilding it.' }
    }
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi; $proj = $envCtx.project; $tia = $envCtx.tia

    $screen = $hmi.Screens | Where-Object { $_.Name -eq 'MotorOverview' } | Select-Object -First 1
    if (-not $screen) { $screen = $hmi.Screens.Create('MotorOverview') }
    $existing = @($screen.ScreenItems)
    if ($existing.Count -gt 0 -and -not $toolArgs.wipe) {
        return "Refusing to redesign '$($screen.Name)': it already contains $($existing.Count) item(s) and this tool deletes every one of them. Re-run with wipe=true to proceed (a pre-edit backup is taken first)."
    }
    foreach ($it in $existing) { $it.Delete() }

    $screen.Width = 1024; $screen.Height = 600
    $screen.BackColor = (C 244 246 250)

    $dark   = C 15 43 70
    $accent = C 0 166 237
    $green  = C 22 163 74
    $red    = C 220 38 38
    $card   = C 255 255 255
    $muted  = C 100 116 139
    $ink    = C 15 23 42

    $hdr = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'Header'
    $hdr.Left = 0; $hdr.Top = 0; $hdr.Width = 1024; $hdr.Height = 84
    $hdr.BackColor = $dark; $hdr.BorderWidth = 0

    $bar = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'AccentBar'
    $bar.Left = 0; $bar.Top = 84; $bar.Width = 1024; $bar.Height = 4
    $bar.BackColor = $accent; $bar.BorderWidth = 0

    $title = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'Title'
    $title.Left = 40; $title.Top = 14; $title.Width = 600; $title.Height = 40
    Set-HmiText $title.Text 'MOTOR DEMO'
    $title.ForeColor = (C 255 255 255); $title.Font.Size = 22
    $title.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold

    $sub = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'Subtitle'
    $sub.Left = 40; $sub.Top = 52; $sub.Width = 600; $sub.Height = 24
    Set-HmiText $sub.Text 'S7-1500  ·  WinCC Unified  ·  generated via Openness'
    $sub.ForeColor = (C 148 163 184); $sub.Font.Size = 10

    $c1 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'CardStatus'
    $c1.Left = 40; $c1.Top = 120; $c1.Width = 300; $c1.Height = 220
    $c1.BackColor = $card; $c1.BorderColor = (C 226 232 240); $c1.BorderWidth = 1

    $cap1 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'StatusCaption'
    $cap1.Left = 60; $cap1.Top = 136; $cap1.Width = 260; $cap1.Height = 20
    Set-HmiText $cap1.Text 'MOTOR STATUS'
    $cap1.ForeColor = $muted; $cap1.Font.Size = 9

    $body = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiCircle]) 'MotorBody'
    $body.CenterX = 135; $body.CenterY = 215; $body.Radius = 45
    $body.BackColor = (C 51 65 85); $body.BorderColor = (C 30 41 59); $body.BorderWidth = 2

    $shaft = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'MotorShaft'
    $shaft.Left = 180; $shaft.Top = 205; $shaft.Width = 60; $shaft.Height = 20
    $shaft.BackColor = (C 148 163 184); $shaft.BorderWidth = 0

    $lamp = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiCircle]) 'StatusLamp'
    $lamp.CenterX = 100; $lamp.CenterY = 290; $lamp.Radius = 10
    $lamp.BackColor = $green; $lamp.BorderWidth = 0

    $stat = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'StatusText'
    $stat.Left = 120; $stat.Top = 277; $stat.Width = 200; $stat.Height = 26
    Set-HmiText $stat.Text 'RUNNING'
    $stat.ForeColor = $green; $stat.Font.Size = 12
    $stat.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold

    $c2 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'CardSpeed'
    $c2.Left = 370; $c2.Top = 120; $c2.Width = 300; $c2.Height = 220
    $c2.BackColor = $card; $c2.BorderColor = (C 226 232 240); $c2.BorderWidth = 1

    $cap2 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'SpeedCaption'
    $cap2.Left = 390; $cap2.Top = 136; $cap2.Width = 260; $cap2.Height = 20
    Set-HmiText $cap2.Text 'SPEED  [rpm]'
    $cap2.ForeColor = $muted; $cap2.Font.Size = 9

    $speedBg = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'SpeedBarBg'
    $speedBg.Left = 390; $speedBg.Top = 208; $speedBg.Width = 260; $speedBg.Height = 28
    $speedBg.BackColor = (C 226 232 240); $speedBg.BorderWidth = 0

    $speed = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Widgets.HmiIOField]) 'SpeedField'
    $speed.Left = 390; $speed.Top = 180; $speed.Width = 260; $speed.Height = 80
    $speed.ProcessValue = 'MotorTags.MotorSpeed'
    $speed.ForeColor = $ink; $speed.Font.Size = 28
    $speed.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold

    $unit = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'SpeedHint'
    $unit.Left = 390; $unit.Top = 270; $unit.Width = 260; $unit.Height = 24
    Set-HmiText $unit.Text 'live value from MotorSimulation_DB.Speed'
    $unit.ForeColor = $muted; $unit.Font.Size = 9

    $c3 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) 'CardControls'
    $c3.Left = 700; $c3.Top = 120; $c3.Width = 284; $c3.Height = 220
    $c3.BackColor = $card; $c3.BorderColor = (C 226 232 240); $c3.BorderWidth = 1

    $cap3 = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'ControlsCaption'
    $cap3.Left = 720; $cap3.Top = 136; $cap3.Width = 244; $cap3.Height = 20
    Set-HmiText $cap3.Text 'CONTROLS'
    $cap3.ForeColor = $muted; $cap3.Font.Size = 9

    $start = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Widgets.HmiButton]) 'StartButton'
    $start.Left = 720; $start.Top = 180; $start.Width = 244; $start.Height = 56
    Set-HmiText $start.Text 'START'
    $start.BackColor = $green; $start.ForeColor = (C 255 255 255); $start.Font.Size = 14
    $start.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold

    $stop = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Widgets.HmiButton]) 'StopButton'
    $stop.Left = 720; $stop.Top = 252; $stop.Width = 244; $stop.Height = 56
    Set-HmiText $stop.Text 'STOP'
    $stop.BackColor = $red; $stop.ForeColor = (C 255 255 255); $stop.Font.Size = 14
    $stop.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold

    $foot = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'Footer'
    $foot.Left = 40; $foot.Top = 560; $foot.Width = 600; $foot.Height = 24
    Set-HmiText $foot.Text 'Generated by AI agent via TIA Portal Openness'
    $foot.ForeColor = (C 148 163 184); $foot.Font.Size = 9

    # Deliberately NOT saved: persistence is the caller's decision (save_project).
    $count = @($screen.ScreenItems).Count
    return "Screen MotorOverview redesigned: $count items, palette applied, motor icon drawn. NOT saved - call save_project to persist."
}

# tia_portal_animate_screen: add tag/flashing dynamizations
Register-Tool 'tia_portal_animate_screen' 'Add tag-visible and flashing animations to MotorOverview items.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi; $proj = $envCtx.project

    $green = C 22 163 74
    $ink   = C 15 23 42

    function Add-TagDyn([string]$itemName, [string]$propName, [string]$tag) {
        $scr = $hmi.Screens | Where-Object { $_.Name -eq 'MotorOverview' } | Select-Object -First 1
        $it = @($scr.ScreenItems | Where-Object { $_.Name -eq $itemName }) | Select-Object -First 1
        if (-not $it) { throw "Item '$itemName' not found." }
        $comp = $null
        try {
            $comp = ([Siemens.Engineering.IEngineeringObject]$it).GetComposition('Dynamizations')
        } catch {
            throw "ANIM: GetComposition threw $($_.Exception.GetType().Name): $($_.Exception.Message)"
        }
        if ($null -eq $comp) {
            $infos = @($it.GetCompositionInfos() | ForEach-Object { $_.Name })
            throw "ANIM: Dynamizations composition null on item '$itemName' (type=$($it.GetType().FullName), name=$($it.Name)); composition infos: [$($infos -join ',')]"
        }
        Write-DebugLog "ANIM TRACE: $itemName prop=$propName comp type=$($comp.GetType().FullName)"
        $m = $comp.GetType().GetMethods() | Where-Object { $_.Name -eq 'Create' -and $_.IsGenericMethodDefinition } | Select-Object -First 1
        if ($null -eq $m) { throw "ANIM: no generic Create found on Dynamizations composition of '$itemName'" }
        Write-DebugLog "ANIM TRACE: create-method=$($m.Name) paramcount=$($m.GetParameters().Count)"
        $vd = $m.MakeGenericMethod([Siemens.Engineering.HmiUnified.UI.Dynamization.TagDynamization]).Invoke($comp, @($propName))
        if ($null -eq $vd) { throw "ANIM: TagDynamization creation returned null on '$itemName' ($propName)" }
        Write-DebugLog "ANIM TRACE: dyn created ok"
        $vd.Tag = $tag
        return "$itemName.$propName <- $tag"
    }

    $msgs = @()
    $msgs += Add-TagDyn 'StatusLamp' 'Visible' 'MotorTags.MotorRunning'

    # ensure RunningText exists BEFORE animating it (design creates 20 items; RunningText is animate's own)
    $scr = $hmi.Screens | Where-Object { $_.Name -eq 'MotorOverview' } | Select-Object -First 1
    if (-not (@($scr.ScreenItems | Where-Object { $_.Name -eq 'RunningText' }))) {
        $rt = Get-OrCreateItem $scr ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) 'RunningText'
        $rt.Left = 120; $rt.Top = 252; $rt.Width = 160; $rt.Height = 26
        Set-HmiText $rt.Text 'RUNNING'
        $rt.ForeColor = $green; $rt.Font.Size = 12
        $rt.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold
        $msgs += "RunningText created"
    }
    $msgs += Add-TagDyn 'RunningText' 'Visible' 'MotorTags.MotorRunning'

    $cap1 = @($scr.ScreenItems | Where-Object { $_.Name -eq 'StatusCaption' }) | Select-Object -First 1
    if ($cap1) {
        $comp = ([Siemens.Engineering.IEngineeringObject]$cap1).GetComposition('Dynamizations')
        if ($null -eq $comp) { throw "ANIM: Dynamizations null on StatusCaption" }
        $m = $comp.GetType().GetMethods() | Where-Object { $_.Name -eq 'Create' -and $_.IsGenericMethodDefinition } | Select-Object -First 1
        $fd = $m.MakeGenericMethod([Siemens.Engineering.HmiUnified.UI.Dynamization.Flashing.FlashingDynamization]).Invoke($comp, @('ForeColor'))
        $fd.Color = $green; $fd.AlternateColor = $ink
        $fd.FlashingCondition = [Siemens.Engineering.HmiUnified.UI.Dynamization.Flashing.FlashingCondition]::Always
        $fd.FlashingRate = [Siemens.Engineering.HmiUnified.UI.Dynamization.Flashing.FlashingRate]::Fast
        $msgs += "StatusCaption.ForeColor flashing green<->ink"
    }

    # Deliberately NOT saved: persistence is the caller's decision (save_project).
    return (($msgs -join '; ') + ' - NOT saved, call save_project to persist.')
}

# tia_portal_script_export: export an HMI script module to learn/produce .hmi.yml + .hmi.js
Register-Tool 'tia_portal_script_export' 'Export an HMI script module to a folder as <name>.hmi.yml + <name>.hmi.js.' @{
    type = 'object'
    properties = @{
        moduleName = @{ type = 'string'; description = 'Script module name to export (e.g. MotorScripts).' }
        destFolder = @{ type = 'string'; description = 'Destination folder (created if needed).' }
    }
    required = @('moduleName', 'destFolder')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi; $proj = $envCtx.project

    $moduleName = $toolArgs.moduleName
    $destFolder = $toolArgs.destFolder
    $root = $script:aiRoot
    $full = [System.IO.Path]::GetFullPath($destFolder)
    if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { throw "destFolder must be inside '$root' (got '$full')." }
    if (-not (Test-Path $destFolder)) { New-Item -ItemType Directory -Path $destFolder | Out-Null }

    $mod = @($hmi.Scripts | Where-Object { $_.Name -eq $moduleName }) | Select-Object -First 1
    if (-not $mod) { throw "Script module '$moduleName' not found." }

    $files = $mod.Export((New-Object System.IO.DirectoryInfo($destFolder)))
    $out = @()
    foreach ($f in $files) { $out += "$($f.FullName) ($($f.Length) bytes)" }
    return ($out -join "`n")
}

# tia_portal_script_import: import an HMI script module from .hmi.yml + .hmi.js
Register-Tool 'tia_portal_script_import' 'Import an HMI script module from a folder containing <name>.hmi.yml + <name>.hmi.js.' @{
    type = 'object'
    properties = @{
        moduleName = @{ type = 'string'; description = 'Script module name (must match the yml top key).' }
        srcFolder = @{ type = 'string'; description = 'Folder containing <name>.hmi.yml and <name>.hmi.js.' }
    }
    required = @('moduleName', 'srcFolder')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi; $proj = $envCtx.project

    $srcFolder = $toolArgs.srcFolder
    $root = $script:aiRoot
    $full = [System.IO.Path]::GetFullPath($srcFolder)
    if (-not $full.StartsWith($root, [System.StringComparison]::OrdinalIgnoreCase)) { throw "srcFolder must be inside '$root' (got '$full')." }
    if (-not (Test-Path $srcFolder)) { throw "Folder not found: $srcFolder" }

    $yml = Join-Path $srcFolder "$($toolArgs.moduleName).hmi.yml"
    $js  = Join-Path $srcFolder "$($toolArgs.moduleName).hmi.js"
    if (-not (Test-Path $yml)) { throw "$yml not found." }
    if (-not (Test-Path $js))  { throw "$js not found." }

    # idempotency note: HmiScriptModule has NO Delete() in Openness V21 — existing modules
    # cannot be removed programmatically. Try Import anyway; report clearly if it fails.
    $existing = @($hmi.Scripts | Where-Object { $_.Name -eq $toolArgs.moduleName }) | Select-Object -First 1
    $note = ''
    if ($existing) {
        $note = "Module '$($toolArgs.moduleName)' already exists in the project (Openness V21 has no programmatic delete for script modules; replace it in the TIA GUI if needed). Import result follows."
    }
    try {
        $hmi.Scripts.Import((New-Object System.IO.DirectoryInfo($srcFolder)))
    } catch {
        if ($existing) { return "$note Import failed: $($_.Exception.Message)" }
        throw
    }
    # Deliberately NOT saved: persistence is the caller's decision (save_project).
    if ($note) { return ($note + ' NOT saved - call save_project to persist.') }
    return "Script module '$($toolArgs.moduleName)' imported from $srcFolder. NOT saved - call save_project to persist."
}

# tia_portal_status: environment + allowlisted-project attachment check
Register-Tool 'tia_portal_status' 'Report the TIA Openness environment, the allowed-projects list, and whether an allowlisted project is attached in a GUI instance.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("api directory: $apiDir")
    $allowed = Get-AllowedProjects
    [void]$sb.AppendLine("Allowed projects: $(if ($allowed.Count) { $allowed -join '; ' } else { '<none - everything blocked>' })")
    $procs = @([Siemens.Engineering.TiaPortal]::GetProcesses() | Where-Object { $_.ProjectPath -ne $null })
    [void]$sb.AppendLine("TIA instances with a project open: $($procs.Count)")
    foreach ($pr in $procs) {
        $ok = Test-AllowedProject $pr.ProjectPath.FullName
        [void]$sb.AppendLine(("  pid {0} allowed={1} project={2}" -f $pr.Id, $ok, $pr.ProjectPath.FullName))
    }
    $proc = $procs | Where-Object { Test-AllowedProject $_.ProjectPath.FullName } | Select-Object -First 1
    if ($proc) {
        # The handler is already registered by Connect-Hmi -> Connect-Project for this call;
        # attaching a second time here would add a second Openness connection.
        [void]$sb.AppendLine("Attached to allowed project: True (pid $($proc.Id)), mode GUI")
    } else {
        [void]$sb.AppendLine("Attached to allowed project: False")
    }
    if ($script:confirmSubs) {
        [void]$sb.AppendLine("Confirmation handler: registered (answered $($script:confirmStats.Answered), notifications $($script:confirmStats.Notifications), unanswered $($script:confirmStats.Unanswered))")
    } else {
        $why = if (-not $script:autoApproveOpenness) { 'disabled by -NoAutoApproveOpenness' } else { 'not registered yet' }
        [void]$sb.AppendLine("Confirmation handler: not registered ($why)")
    }
    [void]$sb.AppendLine("Openness thread: $([System.Threading.Thread]::CurrentThread.GetApartmentState())")
    $uia = @([AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'UIAutomationClient' }).Count -gt 0
    [void]$sb.AppendLine("UI Automation loaded: $uia$(if ($uia) { ' (PLCSIM helpers or -UiaApprover)' } else { ' (none)' })")
    [void]$sb.AppendLine("Allowed root: $($script:aiRoot)")
    return $sb.ToString()
}

# ===================== New capability tools (V21 gaps) =====================

# ---- shared helpers for the new tools ----
$script:itemTypes = @{
    rectangle = 'Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle'
    circle    = 'Siemens.Engineering.HmiUnified.UI.Shapes.HmiCircle'
    text      = 'Siemens.Engineering.HmiUnified.UI.Shapes.HmiText'
    button    = 'Siemens.Engineering.HmiUnified.UI.Widgets.HmiButton'
    iofield   = 'Siemens.Engineering.HmiUnified.UI.Widgets.HmiIOField'
    bar       = 'Siemens.Engineering.HmiUnified.UI.Widgets.HmiBar'
}

function Get-WatchTableXmlEntries($table, [string]$kind) {
    $tmpDir = Join-Path $script:aiRoot '_ref\wt_cache'
    if (-not (Test-Path $tmpDir)) { New-Item -ItemType Directory -Path $tmpDir | Out-Null }
    $safe = ($table.Name -replace '[^\w\.-]', '_')
    $file = New-Object System.IO.FileInfo((Join-Path $tmpDir ("$kind`_$safe.xml")))
    if ($file.Exists) { $file.Delete() }
    $table.Export($file, [Siemens.Engineering.ExportOptions]::WithDefaults)
    [xml]$doc = Get-Content $file.FullName -Raw
    $entries = @()
    # SimaticML names are fully qualified (SW.WatchAndForceTables.PlcWatchTableEntry).
    foreach ($n in $doc.SelectNodes('//*[contains(local-name(),"PlcWatchTableEntry") or contains(local-name(),"PlcForceTableEntry")]')) {
        $attrs = @{}
        $al = $n.SelectSingleNode('AttributeList')
        if ($al) { foreach ($a in $al.ChildNodes) { if ($a.NodeType -eq 'Element') { $attrs[$a.Name] = $a.InnerText } } }
        $entries += $attrs
    }
    return ,$entries
}

function Get-LibraryTypeTree($folder) {
    $out = @()
    foreach ($t in $folder.Types) { $out += @{ name = [string]$t.Name; namespace = [string]$t.Namespace; status = [string]$t.Status } }
    foreach ($f in $folder.Folders) { foreach ($x in (Get-LibraryTypeTree $f)) { $out += $x } }
    return ,$out
}

function Get-MasterCopyTree($folder) {
    $out = @()
    foreach ($m in $folder.MasterCopies) { $out += (Get-AttributeMap $m) }
    foreach ($f in $folder.Folders) { foreach ($x in (Get-MasterCopyTree $f)) { $out += $x } }
    return ,$out
}

function Get-SettingsTree($folder, [int]$depth) {
    $node = @{ name = [string]$folder.Name; settings = @(); folders = @() }
    foreach ($s in $folder.Settings) {
        $val = ''
        try { $val = [string]$s.Value } catch { }
        $node.settings += @{ name = [string]$s.Name; value = $val }
    }
    if ($depth -lt 6) { foreach ($f in $folder.Folders) { $node.folders += (Get-SettingsTree $f ($depth + 1)) } }
    return $node
}

function Convert-AttrValue($obj, [string]$name, $value) {
    $cur = $obj.GetAttribute($name)
    if ($cur -is [System.Drawing.Color]) {
        $s = [string]$value
        if ($s -match '^#?([0-9a-fA-F]{6})$') {
            $h = $Matches[1]
            return [System.Drawing.Color]::FromArgb([Convert]::ToInt32($h.Substring(0, 2), 16), [Convert]::ToInt32($h.Substring(2, 2), 16), [Convert]::ToInt32($h.Substring(4, 2), 16))
        }
        if ($s -match '^\s*(\d+)\s*,\s*(\d+)\s*,\s*(\d+)\s*$') {
            return [System.Drawing.Color]::FromArgb([int]$Matches[1], [int]$Matches[2], [int]$Matches[3])
        }
        throw "value for '$name' must be '#RRGGBB' or 'R,G,B'."
    }
    if ($cur.GetType().IsEnum) { return [Enum]::Parse($cur.GetType(), [string]$value, $true) }
    try { return [System.Convert]::ChangeType($value, $cur.GetType()) } catch { return [string]$value }
}

# tia_portal_watch_table_list: watch + force tables with entries (via XML export)
Register-Tool 'tia_portal_watch_table_list' 'List PLC watch tables and force tables with their entries (address, display format, monitor/modify settings).' @{
    type = 'object'
    properties = @{
        plcName = @{ type = 'string'; description = 'Optional PLC name; omit to read every PLC.' }
    }
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' "PLC '$($toolArgs.plcName)' not found in the bound project.") }
    $out = @()
    $warnings = @()
    foreach ($plc in $plcs) {
        $wts = @()
        foreach ($t in $plc.WatchAndForceTableGroup.WatchTables) {
            try { $wts += @{ name = [string]$t.Name; entries = (Get-WatchTableXmlEntries $t 'wt') } }
            catch { $warnings += "watch table '$($t.Name)': $($_.Exception.Message)" }
        }
        $fts = @()
        foreach ($t in $plc.WatchAndForceTableGroup.ForceTables) {
            try { $fts += @{ name = [string]$t.Name; entries = (Get-WatchTableXmlEntries $t 'ft') } }
            catch { $warnings += "force table '$($t.Name)': $($_.Exception.Message)" }
        }
        $out += @{ plc = [string]$plc.Name; watchTables = $wts; forceTables = $fts }
    }
    return (New-NativeOk @{ plcs = $out } $warnings)
} $null 'project'


# tia_portal_s7_debug: live PLC variables over S7comm via the bundled python-snap7 client.
# Reads/writes the PLC itself (TCP 102), so it also works with a real PLC. The IP,
# rack/slot, DB numbers and byte offsets live in tools\s7\s7_config.json.
Register-Tool 'tia_portal_s7_debug' 'Read or write live PLC variables over S7comm (TCP 102) with the bundled Python client. LIVE WATCH: operation=read|watch|snapshot accepts `names` (array of symbolic variables from s7_config.json) and `structured=true` for JSON values; watch supports interval/count/delta. WRITE POLICY: dryRun defaults to true; real writes require dryRun=false, a reason, and the variable name in allow_write in s7_config.json (safety-related names additionally need allowSafety=true). Writes are journalled with old/new values and can be undone with operation=restore. REQUIRES: bound project configured by tia_portal_s7_config; CPU PUT/GET enabled; target DBs standard-layout; EnableLegacyCommunication=True (TLS-only returns 0x81 0x04); TCP 102 reachable (PLCSIM needs virtual-adapter mode, not Softbus). Run operation=doctor on failure. No PLCSIM API; works with a real PLC.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('config','setip','read','watch','snapshot','write','pulse','reset','restore','diag','dump','doctor'); description = 'What to do.' }
        ip = @{ type = 'string'; description = 'PLC IP override for this call (setip persists it).' }
        name = @{ type = 'string'; description = 'Variable name for write/pulse (e.g. RawSetpoint, Ack).' }
        names = @{ type = 'array'; items = @{ type = 'string' }; description = 'Variables to read/watch/snapshot (e.g. ["DB_AdvancedInput.Enable","DB_AdvancedInput.RawSetpoint"]). Omit to use all variables in s7_config.json.' }
        structured = @{ type = 'boolean'; description = 'read/watch/snapshot: emit machine-readable JSON instead of text.' }
        value = @{ type = 'string'; description = 'New value for write.' }
        seconds = @{ type = 'number'; description = 'Pulse duration in seconds for pulse.' }
        interval = @{ type = 'number'; description = 'Watch sampling interval in seconds.' }
        count = @{ type = 'integer'; description = 'Number of watch samples.' }
        group = @{ type = 'string'; description = 'DB group for dump: input or safety.' }
        delta = @{ type = 'boolean'; description = 'watch: report only changes against a baseline snapshot.' }
        baseline = @{ type = 'string'; description = 'watch: baseline snapshot file.' }
        file = @{ type = 'string'; description = 'snapshot: output file.' }
        filter = @{ type = 'string'; description = 'Only variables whose full name contains this text (bounded results).' }
        limit = @{ type = 'integer'; description = 'Maximum number of variables/rows to return.' }
        offset = @{ type = 'integer'; description = 'Skip this many variables/rows after filtering.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $script = Join-Path $PSScriptRoot 'tools\s7\s7_debug.py'
    if (-not (Test-Path -LiteralPath $script)) {
        return (New-NativeFail 'environment' "Bundled S7 client not found at $script")
    }
    $pyCmd = Get-Command 'python.exe' -ErrorAction SilentlyContinue
    if (-not $pyCmd) { return (New-NativeFail 'environment' 'python.exe not found on PATH.') }
    $op = [string]$toolArgs.operation
    # JSON toolArgs are read-only: compute an effective name locally instead.
    $effectiveName = [string]$toolArgs.name
    if (-not $effectiveName -and @($toolArgs.names).Count -gt 0) {
        $effectiveName = [string]@($toolArgs.names)[0]
    }
    $mutating = @('write','pulse','reset','restore') -contains $op
    $dry = $true
    if ($null -ne $toolArgs.dryRun) { $dry = [bool]$toolArgs.dryRun }
    if ($mutating) {
        $reason = [string]$toolArgs.reason
        if (-not $dry -and -not $reason) {
            return (New-NativeFail 'validation_error' 'A reason is required for real writes (dryRun=false).')
        }
        $cfgPathLocal = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
        $cfgLocal = $null
        if (Test-Path -LiteralPath $cfgPathLocal) { try { $cfgLocal = Get-Content -LiteralPath $cfgPathLocal -Raw | ConvertFrom-Json } catch { } }
        # restore replays values captured by our own auto-snapshot; requiring
        # allow_write for every snapshotted variable would make undo impossible.
        if ((-not $dry) -and ($op -ne 'restore')) {
            $allowed = @()
            if ($cfgLocal -and $cfgLocal.allow_write) { $allowed = @($cfgLocal.allow_write) }
            $targetName = $effectiveName
            if ($op -eq 'reset') { $targetName = 'Ack,MotorEnable' }
            foreach ($candidate in ($targetName -split ',')) {
                $candidate = $candidate.Trim()
                if (-not $candidate -or ($allowed -contains $candidate)) { continue }
                $short = ($candidate -split '\.')[-1]
                if ($allowed -contains $short) { continue }
                return (New-NativeFail 'policy' "REFUSED: '$candidate' is not in allow_write. Dry runs are allowed; add the exact name to s7_config.json after review.")
            }
            $fullName = $targetName
            if ($cfgLocal -and $cfgLocal.variables) {
                foreach ($v in @($cfgLocal.variables.PSObject.Properties)) {
                    if ($v.Name -eq $targetName -or $v.Name.EndsWith('.' + $targetName)) { $fullName = $v.Name; break }
                }
            }
            if ($fullName -match '(?i)(safety|f_|fob|rtg1|emergency|estop)' -and -not $toolArgs.allowSafety) {
                return (New-NativeFail 'policy' "REFUSED: '$targetName' is safety-related. Set allowSafety=true and give a reason.")
            }
        }
    }
    if ($op -eq 'doctor') {
        $checks = New-Object System.Collections.ArrayList
        function Add-Check([string]$name, [bool]$ok, [string]$detail, [string]$fix) {
            [void]$checks.Add([ordered]@{ check = $name; ok = $ok; detail = $detail; fix = $fix })
        }
        $cfgPath = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
        $cfg = $null
        if (Test-Path -LiteralPath $cfgPath) { try { $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } catch { } }
        $ip = if ($toolArgs.ip) { [string]$toolArgs.ip } elseif ($cfg -and $cfg.plc_ip) { [string]$cfg.plc_ip } else { '' }
        Add-Check 's7_config' ($null -ne $cfg) "config: $cfgPath" 'Run tia_portal_s7_config'
        $proj = $null; try { $proj = $envCtx.project } catch { }
        Add-Check 'bound_project' ($null -ne $proj) 'Bound TIA project' 'Call bind_project with the .ap21 path'
        if ($proj) {
            function Get-ServiceLocal($o, [Type]$t) {
                $mm = $o.GetType().GetMethods() | Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition } | Select-Object -First 1
                if (-not $mm) { return $null }
                try { return $mm.MakeGenericMethod($t).Invoke($o, @()) } catch { return $null }
            }
            $cpuItem = $null
            foreach ($d in $proj.Devices) {
                foreach ($di in $d.DeviceItems) {
                    $sc = Get-ServiceLocal $di ([Siemens.Engineering.HW.Features.SoftwareContainer])
                    if ($sc -and $sc.Software -is [Siemens.Engineering.SW.PlcSoftware]) { $cpuItem = $di; break }
                }
                if ($cpuItem) { break }
            }
            Add-Check 'cpu_item' ($null -ne $cpuItem) 'CPU device item found' 'Open a project with a PLC'
            if ($cpuItem) {
                $pg = ''; try { $pg = [string]$cpuItem.GetAttribute('ProtectionEnablePutGetCommunication') } catch { }
                Add-Check 'put_get' ($pg -eq 'True') "ProtectionEnablePutGetCommunication=$pg" 'Set CPU protection "Permit access with PUT/GET" and download'
                $op = Get-ServiceLocal $cpuItem ([Siemens.Engineering.Online.OnlineProvider])
                $legacy = ''; try { $legacy = [string]$op.Configuration.EnableLegacyCommunication } catch { }
                Add-Check 'classic_pg' ($legacy -eq 'True') "EnableLegacyCommunication=$legacy (TLS-only returns 0x81 0x04)" 'Set EnableLegacyCommunication=True and download - security trade-off, trusted networks only'
                $std = 0; $opt = 0
                $plcSw = $null
                foreach ($d in $proj.Devices) {
                    foreach ($di in $d.DeviceItems) {
                        $sc = Get-ServiceLocal $di ([Siemens.Engineering.HW.Features.SoftwareContainer])
                        if ($sc -and $sc.Software -is [Siemens.Engineering.SW.PlcSoftware]) { $plcSw = $sc.Software; break }
                    }
                    if ($plcSw) { break }
                }
                if ($plcSw) {
                    foreach ($b in @($plcSw.BlockGroup.Blocks)) {
                        if ($b.GetType().Name -notmatch 'DB$') { continue }
                        $lay = ''; try { $lay = [string]$b.GetAttribute('MemoryLayout') } catch { }
                        if ($lay -eq 'Standard') { $std++ } else { $opt++ }
                    }
                }
                Add-Check 'standard_dbs' ($std -gt 0) "$std standard-layout DBs, $opt optimized (optimized are invisible to S7)" 'Convert target DBs to standard layout, then run tia_portal_s7_config'
            }
        }
        if ($ip) {
            $tcp = $false
            try {
                $tc = New-Object System.Net.Sockets.TcpClient
                try {
                    $iar = $tc.BeginConnect($ip, 102, $null, $null)
                    $tcp = $iar.AsyncWaitHandle.WaitOne(3000)
                    if ($tcp) { $tc.EndConnect($iar) }
                } finally { $tc.Close() }
            } catch { $tcp = $false }
            Add-Check 'tcp_102' $tcp "TCP ${ip}:102 reachable=$tcp" 'Verify CPU IP, PLCSIM Advanced Virtual Eth. Adapter mode (not Softbus), and firewall'
        } else { Add-Check 'tcp_102' $false 'No PLC IP configured' 'Run tia_portal_s7_debug setip <ip>' }
        $ok = @($checks | Where-Object { -not $_.ok }).Count -eq 0
        return (New-NativeOk @{ ok = $ok; ip = $ip; checks = @($checks) })
    }    $connectOps = @('diag','read','watch','snapshot','write','pulse','reset','restore','dump')
    if ($connectOps -contains $op) {
        $cfgNow = $null
        $cfgPathNow = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
        if (Test-Path -LiteralPath $cfgPathNow) { try { $cfgNow = Get-Content -LiteralPath $cfgPathNow -Raw | ConvertFrom-Json } catch { } }
        $ipNow = ''
        if ($toolArgs.ip) { $ipNow = [string]$toolArgs.ip } elseif ($env:S7_PLC_IP) { $ipNow = [string]$env:S7_PLC_IP } elseif ($cfgNow -and $cfgNow.plc_ip) { $ipNow = [string]$cfgNow.plc_ip }
        if (-not $ipNow) { return (New-NativeFail 'validation_error' 'No PLC IP configured. Run setip <ip> (tia_portal_s7_debug operation=setip) or tia_portal_s7_config, or pass ip.') }
    }
    $cli = New-Object 'System.Collections.Generic.List[string]'
    if ($op -eq 'setip') {
        if (-not $toolArgs.ip) { return (New-NativeFail 'validation_error' 'setip needs ip.') }
        [void]$cli.Add('setip'); [void]$cli.Add([string]$toolArgs.ip)
    } else {
        if ($toolArgs.ip) { [void]$cli.Add('--ip'); [void]$cli.Add([string]$toolArgs.ip) }
        if ($toolArgs.filter) { [void]$cli.Add('--filter'); [void]$cli.Add([string]$toolArgs.filter) }
        if ($toolArgs.structured) { [void]$cli.Add('--json') }
        if ($toolArgs.limit) { [void]$cli.Add('--limit'); [void]$cli.Add([string]$toolArgs.limit) }
        if ($toolArgs.offset) { [void]$cli.Add('--offset'); [void]$cli.Add([string]$toolArgs.offset) }
        if ($mutating -and $dry) { [void]$cli.Add('--dry-run') }
        if ($mutating -and $reason) { [void]$cli.Add('--reason'); [void]$cli.Add($reason) }
        if ($mutating -and $toolArgs.allowSafety) { [void]$cli.Add('--allow-safety') }
        [void]$cli.Add($op)
        switch ($op) {
            'read' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } } }
            'watch' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } } }
            'snapshot' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } } }
            'write' { if (-not $effectiveName -or $null -eq $toolArgs.value) { return (New-NativeFail 'validation_error' 'write needs name and value.') }; [void]$cli.Add($effectiveName); [void]$cli.Add([string]$toolArgs.value) }
            'pulse' { if (-not $effectiveName) { return (New-NativeFail 'validation_error' 'pulse needs name.') }; [void]$cli.Add($effectiveName); if ($toolArgs.seconds) { [void]$cli.Add([string]$toolArgs.seconds) } }
            'watch' { if ($toolArgs.interval) { [void]$cli.Add('--interval'); [void]$cli.Add([string]$toolArgs.interval) }; if ($toolArgs.count) { [void]$cli.Add('--count'); [void]$cli.Add([string]$toolArgs.count) }; if ($toolArgs.delta) { [void]$cli.Add('--delta') }; if ($toolArgs.baseline) { [void]$cli.Add('--baseline'); [void]$cli.Add([string]$toolArgs.baseline) } }
            'snapshot' { if ($toolArgs.file) { [void]$cli.Add('--file'); [void]$cli.Add([string]$toolArgs.file) } }
            'restore' { if ($toolArgs.file) { [void]$cli.Add('--file'); [void]$cli.Add([string]$toolArgs.file) } }
            'dump'  { if ($toolArgs.group) { [void]$cli.Add('--group'); [void]$cli.Add([string]$toolArgs.group) } }
        }
    }
    $argLine = ($cli | ForEach-Object { '"' + ([string]$_ -replace '"', '\"') + '"' }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pyCmd.Source
    # quote the full command line safely (script path may contain spaces)
    $psi.Arguments = '"' + ($script -replace '"','\"') + '" ' + $argLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try { [void]$proc.Start() } catch { return (New-NativeFail 'environment' "cannot start python.exe: $($_.Exception.Message)") }
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    foreach ($wline in @($stdout -split '\r?\n')) { if ($wline -match '^WRITE ') { Write-S7WriteRecord $wline ([string]$toolArgs.reason) } }
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        $detail = $stderr.Trim()
        if (-not $detail) { $detail = "S7 client exited with code $($proc.ExitCode)" }
        return (New-NativeFail 'runtime' $detail)
    }
    return (New-NativeOk @{ operation = $op; stdout = $stdout; stderr = $stderr; exitCode = $proc.ExitCode })
} $null 'project'


# tia_portal_s7_config: generate the S7 client config from every standard-layout DB.
# tia_portal_live_router: reach live PLC variables through whichever channel is
# open, instead of only S7comm. The plant setting "Permit access with PUT/GET"
# is off by default, and many plants keep it off on purpose, so the router probes
# s7comm (TCP 102) -> OPC UA (TCP 4840) -> Web server Web API (HTTPS /api/jsonrpc)
# -> PLCSIM Advanced Simulation Runtime API in preference order, reports why each
# unavailable channel is unavailable with the concrete fix, and then runs
# read/watch/snapshot/write/restore over the first channel that answers.
# operation=probe is the entry point on a new machine.
#
# plcsim is simulator-only: it reads the simulated PLC's tag memory through the
# PLCSIM Advanced API (plcsim_bridge.ps1), so it survives PUT/GET disabled,
# TLS-only web server, no OPC UA license and a dead web server - but a real CPU
# has no Simulation Runtime, so it never bypasses plant protection.
#
# The write contract is identical to tia_portal_s7_debug: dryRun defaults to true,
# a real write needs dryRun=false plus a reason plus the variable name in allow_write
# of s7_config.json, safety-related names additionally need allowSafety=true, and
# every applied write is journalled (WRITE lines -> project action journal) and can
# be undone with operation=restore.
Register-Tool 'tia_portal_live_router' 'Read or write live PLC variables through whichever live channel is reachable. Channels in preference order: s7comm (TCP 102, bundled snap7 client, needs CPU "Permit access with PUT/GET" + EnableLegacyCommunication), opcua (OPC UA server of the CPU, TCP 4840, independent of PUT/GET; optional dependency python -m pip install asyncua), webapi (CPU web server Web API, HTTPS POST /api/jsonrpc, JSON-RPC 2.0; needs a web-server user and a watch table assigned to the web server - tia_portal_watch_table_web_enable), plcsim (PLCSIM Advanced Simulation Runtime API through plcsim_bridge.ps1; SIMULATOR-ONLY: it reads the simulated PLC tag memory directly, so it keeps working with PUT/GET disabled, TLS-only, no OPC UA license and no web server, but a real CPU has no Simulation Runtime - there use OPC UA, the Web API or the TIA online watch table). operation=probe lists every channel with its reachability, the reason and the fix. read/watch/record/snapshot write restore then use the first available channel unless channel pins one. operation=record is a READ-ONLY file logger: it polls the chosen channel at interval seconds and appends timestamped rows to a CSV (out). trigger=Name OP value (OP in >= <= == != > <, value a number or true/false, e.g. RawSetpoint>500 or Enable==true) marks the firing sample (trig=1) and ends the recording postTrigger seconds later; duration bounds every recording (the wrapper waits for the process). preTrigger>0 switches to window mode: the last N samples live in a RAM ring buffer and are written only when the trigger fires. Timestamps are host-side; sampling is polling, not cycle-synchronous. Endpoints live in tools\s7\live_channels.json (no credentials in it: user/password come from S7_OPCUA_* / S7_WEBAPI_* environment variables). WRITE POLICY is the same as tia_portal_s7_debug. On a plant CPU where S7comm is closed, the Web API remains usable even with PUT/GET disabled because it is a configured, authorised channel.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('probe','channels','read','watch','record','snapshot','write','restore','diag'); description = 'probe/channels = channel availability; the rest run over the best channel.' }
        names = @{ type = 'array'; items = @{ type = 'string' }; description = 'Variables to read/watch/snapshot (e.g. ["DB_AdvancedInput.Enable","DB_AdvancedInput.RawSetpoint"]). Omit = all variables in s7_config.json.' }
        name = @{ type = 'string'; description = 'Variable name for write.' }
        value = @{ type = 'string'; description = 'New value for write.' }
        channel = @{ type = 'string'; enum = @('s7comm','opcua','webapi','plcsim'); description = 'Pin one channel instead of using the first available. plcsim is simulator-only (PLCSIM Advanced instance).' }
        structured = @{ type = 'boolean'; description = 'Machine-readable JSON output instead of text.' }
        dryRun = @{ type = 'boolean'; description = 'write: preview old/proposed values without writing (default true).' }
        reason = @{ type = 'string'; description = 'Required for real writes (dryRun=false); stored in the audit journal.' }
        allowSafety = @{ type = 'boolean'; description = 'Explicit opt-in for safety-named variables (also needs allow_write).' }
        interval = @{ type = 'number'; description = 'Watch/record sampling interval in seconds (watch default 1, record default 0.1).' }
        count = @{ type = 'integer'; description = 'Number of watch samples.' }
        delta = @{ type = 'boolean'; description = 'watch: report only changes.' }
        out = @{ type = 'string'; description = 'record: CSV output file (default tools\s7\s7_recording.csv).' }
        duration = @{ type = 'number'; description = 'record: maximum recording length in seconds; required when trigger is set (default 10 without trigger).' }
        trigger = @{ type = 'string'; description = 'record: mark/stop condition "Name OP value" with OP in >= <= == != > < and value a number or true/false (e.g. "RawSetpoint>500", "Enable==true").' }
        preTrigger = @{ type = 'integer'; description = 'record: window mode - keep the last N samples in a RAM ring buffer and write them to the CSV only when the trigger fires.' }
        postTrigger = @{ type = 'number'; description = 'record: seconds to keep recording after the trigger fires (default 2).' }
        file = @{ type = 'string'; description = 'snapshot: output file; restore: input file.' }
        filter = @{ type = 'string'; description = 'Only variables whose full name contains this text.' }
        limit = @{ type = 'integer'; description = 'Maximum number of variables to return.' }
        offset = @{ type = 'integer'; description = 'Skip this many variables after filtering.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $scriptPath = Join-Path $PSScriptRoot 'tools\s7\live_router.py'
    if (-not (Test-Path -LiteralPath $scriptPath)) {
        return (New-NativeFail 'environment' "Live channel router not found at $scriptPath")
    }
    $pyCmd = Get-Command 'python.exe' -ErrorAction SilentlyContinue
    if (-not $pyCmd) { return (New-NativeFail 'environment' 'python.exe not found on PATH.') }
    $op = [string]$toolArgs.operation
    $effectiveName = [string]$toolArgs.name
    if (-not $effectiveName -and @($toolArgs.names).Count -gt 0) { $effectiveName = [string]@($toolArgs.names)[0] }
    $dry = $true
    if ($null -ne $toolArgs.dryRun) { $dry = [bool]$toolArgs.dryRun }
    if ($op -eq 'write') {
        $reason = [string]$toolArgs.reason
        if (-not $dry -and -not $reason) {
            return (New-NativeFail 'validation_error' 'A reason is required for real writes (dryRun=false).')
        }
        if (-not $dry) {
            $cfgPathLocal = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
            $cfgLocal = $null
            if (Test-Path -LiteralPath $cfgPathLocal) { try { $cfgLocal = Get-Content -LiteralPath $cfgPathLocal -Raw | ConvertFrom-Json } catch { } }
            $allowed = @()
            if ($cfgLocal -and $cfgLocal.allow_write) { $allowed = @($cfgLocal.allow_write) }
            $target = $effectiveName
            $hit = $false
            foreach ($candidate in ($target -split ',')) {
                $candidate = $candidate.Trim()
                if (-not $candidate) { continue }
                if ($allowed -contains $candidate) { $hit = $true; continue }
                $short = ($candidate -split '\.')[-1]
                if ($allowed -contains $short) { $hit = $true; continue }
                return (New-NativeFail 'policy' "REFUSED: '$candidate' is not in allow_write. Dry runs are allowed; add the exact name to s7_config.json after review.")
            }
            $fullName = $target
            if ($cfgLocal -and $cfgLocal.variables) {
                foreach ($v in @($cfgLocal.variables.PSObject.Properties)) {
                    if ($v.Name -eq $target -or $v.Name.EndsWith('.' + $target)) { $fullName = $v.Name; break }
                }
            }
            if ($fullName -match '(?i)(safety|f_|fob|rtg1|emergency|estop)' -and -not $toolArgs.allowSafety) {
                return (New-NativeFail 'policy' "REFUSED: '$target' is safety-related. Set allowSafety=true and give a reason.")
            }
        }
    }
    $cli = New-Object 'System.Collections.Generic.List[string]'
    if ($toolArgs.channel) { [void]$cli.Add('--channel'); [void]$cli.Add([string]$toolArgs.channel) }
    if ($toolArgs.structured) { [void]$cli.Add('--json') }
    if ($toolArgs.filter) { [void]$cli.Add('--filter'); [void]$cli.Add([string]$toolArgs.filter) }
    if ($toolArgs.limit) { [void]$cli.Add('--limit'); [void]$cli.Add([string]$toolArgs.limit) }
    if ($toolArgs.offset) { [void]$cli.Add('--offset'); [void]$cli.Add([string]$toolArgs.offset) }
    if ($op -eq 'write') {
        if ($dry) { [void]$cli.Add('--dry-run') }
        if ($reason) { [void]$cli.Add('--reason'); [void]$cli.Add($reason) }
        if ($toolArgs.allowSafety) { [void]$cli.Add('--allow-safety') }
    }
    [void]$cli.Add($op)
    switch ($op) {
        'read' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } } }
        'watch' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } }
                  if ($toolArgs.interval) { [void]$cli.Add('--interval'); [void]$cli.Add([string]$toolArgs.interval) }
                  if ($toolArgs.count) { [void]$cli.Add('--count'); [void]$cli.Add([string]$toolArgs.count) }
                  if ($toolArgs.delta) { [void]$cli.Add('--delta') } }
        'record' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } }
                   if ($toolArgs.out) { [void]$cli.Add('--out'); [void]$cli.Add([string]$toolArgs.out) }
                   if ($toolArgs.interval) { [void]$cli.Add('--interval'); [void]$cli.Add([string]$toolArgs.interval) }
                   if ($toolArgs.duration) { [void]$cli.Add('--duration'); [void]$cli.Add([string]$toolArgs.duration) }
                   if ($toolArgs.trigger) { [void]$cli.Add('--trigger'); [void]$cli.Add([string]$toolArgs.trigger) }
                   if ($toolArgs.preTrigger) { [void]$cli.Add('--pre-trigger'); [void]$cli.Add([string]$toolArgs.preTrigger) }
                   if ($toolArgs.postTrigger) { [void]$cli.Add('--post-trigger'); [void]$cli.Add([string]$toolArgs.postTrigger) } }
        'snapshot' { foreach ($n in @($toolArgs.names)) { if ($n) { [void]$cli.Add([string]$n) } }
                     if ($toolArgs.file) { [void]$cli.Add('--file'); [void]$cli.Add([string]$toolArgs.file) } }
        'write' { if (-not $effectiveName -or $null -eq $toolArgs.value) { return (New-NativeFail 'validation_error' 'write needs name and value.') }
                  [void]$cli.Add($effectiveName); [void]$cli.Add([string]$toolArgs.value) }
        'restore' { if ($toolArgs.file) { [void]$cli.Add('--file'); [void]$cli.Add([string]$toolArgs.file) }
                    if ($reason) { [void]$cli.Add('--reason'); [void]$cli.Add($reason) } }
        'probe' { if ($toolArgs.dryRun) { [void]$cli.Add('--fast') } }
    }
    $argLine = ($cli | ForEach-Object { '"' + ([string]$_ -replace '"', '\"') + '"' }) -join ' '
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pyCmd.Source
    $psi.Arguments = '"' + ($scriptPath -replace '"','\"') + '" ' + $argLine
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try { [void]$proc.Start() } catch { return (New-NativeFail 'environment' "cannot start python.exe: $($_.Exception.Message)") }
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    foreach ($wline in @($stdout -split '\r?\n')) { if ($wline -match '^WRITE ') { Write-S7WriteRecord $wline ([string]$toolArgs.reason) } }
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        $detail = $stderr.Trim()
        if (-not $detail) { $detail = "live_router exited with code $($proc.ExitCode)" }
        return (New-NativeFail 'runtime' $detail)
    }
    return (New-NativeOk @{ operation = $op; channel = [string]$toolArgs.channel; stdout = $stdout; stderr = $stderr; exitCode = $proc.ExitCode })
} $null 'project'


# tia_portal_watch_table_web_enable: make a watch table visible to the CPU web
# server. This is the engineering-time half of the Web API channel: it assigns an
# existing watch table to the web server through the Openness
# WatchAndForceTableAccessManager service on the PLC device item and sets the
# access rule, so TIA can download it with the hardware configuration. Without an
# assigned table the Web API has nothing to serve. Held in memory until
# save_project; the CPU properties themselves are not touched here.
Register-Tool 'tia_portal_watch_table_web_enable' 'Assign a PLC watch table to the CPU web server (Web server > Watch tables) and set whether the web server may read only or read/write. Uses the Openness WatchAndForceTableAccessManager service on the PLC device item (WatchtableAccessRules + WatchAndForceTableAccess). access: Read = read only, Write = read/write (the TIA UI "Read/Write" option). Requires: bound project and an existing watch table (tia_portal_watch_table_generate creates one). The assignment is held in memory until save_project and only reaches the CPU with a hardware+software download, so the Web API serves the table afterwards. dryRun validates only. open shows the current rules.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('enable','open'); description = 'Default: enable (assign + set access); open = list the current web-server watch-table rules.' }
        tableName = @{ type = 'string'; description = 'Name of the existing PLC watch table to assign.' }
        access = @{ type = 'string'; enum = @('Read','Write','ReadWrite'); description = 'Access the web server gets for this table (default Read). Read = read only, Write/ReadWrite = read/write.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to the first PLC with the service).' }
        dryRun = @{ type = 'boolean'; description = 'Preview without mutation.' }
    }
    required = @('tableName')
} {
    param($envCtx, $toolArgs)
    if ($script:readOnly -and [string]$toolArgs.operation -ne 'open') {
        return (New-NativeFail 'readonly' 'This tool changes the project; read-only mode forbids it.')
    }
    $op = [string]$toolArgs.operation
    if ([string]::IsNullOrWhiteSpace($op)) { $op = 'enable' }
    $table = [string]$toolArgs.tableName
    if ($op -eq 'enable' -and [string]::IsNullOrWhiteSpace($table)) {
        return (New-NativeFail 'validation_error' 'tableName is required.')
    }
    $access = if ($toolArgs.access) { [string]$toolArgs.access } else { 'Read' }
    if (@('Read','Write') -notcontains $access) {
        if ($access -eq 'ReadWrite') { $access = 'Write' }
        else { return (New-NativeFail 'validation_error' 'access must be Read, Write or ReadWrite.') }
    }
    $dry = $false
    if ($null -ne $toolArgs.dryRun) { $dry = [bool]$toolArgs.dryRun }
    $proj = $null
    try { $proj = $envCtx.project } catch { }
    if ($null -eq $proj) { return (New-NativeFail 'validation_error' 'No bound project. Call bind_project first.') }
    $plcs = Get-PlcSoftwares $proj $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $tableNames = @{}
    $tableObj = $null
    $plcSwUsed = $null
    foreach ($plcSw in $plcs) {
        foreach ($t in @($plcSw.WatchAndForceTableGroup.WatchTables)) {
            $tableNames[[string]$t.Name] = [string]$plcSw.Name
            if ($t.Name -eq $table) { $tableObj = $t }
        }
        if ($op -eq 'open' -or [string]::IsNullOrWhiteSpace($table) -or $tableNames.ContainsKey($table)) { $plcSwUsed = $plcSw; break }
        if ($null -eq $plcSwUsed) { $plcSwUsed = $plcSw }
    }
    if ($op -eq 'enable' -and $table -and -not $tableNames.ContainsKey($table)) {
        return (New-NativeFail 'validation_error' "watch table '$table' not found in the project. Existing watch tables: $((@($tableNames.Keys) | Sort-Object) -join ', '). Create one with tia_portal_watch_table_generate.")
    }
    if ($null -eq $plcSwUsed) { $plcSwUsed = $plcs[0] }
    $plcItem = $null
    foreach ($device in $proj.Devices) {
        foreach ($item in $device.DeviceItems) {
            $sw = Find-PlcSoftware $item
            if ($sw -and $sw.Name -eq $plcSwUsed.Name) { $plcItem = $item; break }
        }
        if ($plcItem) { break }
    }
    if ($null -eq $plcItem) { return (New-NativeFail 'validation_error' 'PLC device item not found for the software container.') }
    try {
        # GetService is generic: there is no 1-argument PowerShell overload
        $mgr = Invoke-GetService $plcItem ([Siemens.Engineering.HW.Features.WatchAndForceTableAccessManager])
    } catch {
        return (New-NativeFail 'validation_error' "Openness could not provide WatchAndForceTableAccessManager: $($_.Exception.Message)")
    }
    if ($null -eq $mgr) {
        return (New-NativeFail 'validation_error', 'This CPU/device item does not expose the WatchAndForceTableAccessManager service (web-server watch tables are an S7-1500 feature).')
    }
    $rules = @()
    foreach ($r in @($mgr.WatchtableAccessRules)) {
        $tname = ''
        try { $tname = [string]$r.WatchTable.Name } catch { }
        $taccess = ''
        try { $taccess = [string]$r.Access } catch { }
        $rules += @{ table = $tname; access = $taccess }
    }
    if ($op -eq 'open') {
        return (New-NativeOk @{ operation = 'open'; plc = [string]$plcSwUsed.Name; rules = @($rules) })
    }
    $existing = @($rules | Where-Object { $_.table -eq $table })
    if ($dry) {
        return (New-NativeOk @{ table = $table; access = $access; assigned = ($existing.Count -gt 0); currentAccess = $(if ($existing.Count) { $existing[0].access } else { $null }); dryRun = $true; changed = $false })
    }
    if ($existing.Count -gt 0) {
        $ruleObj = @($mgr.WatchtableAccessRules) | Where-Object { try { $_.WatchTable.Name -eq $table } catch { $false } } | Select-Object -First 1
        try { $ruleObj.Access = $access } catch {
            return (New-NativeFail 'engineering_rejected' "could not set access '$access' on '$table': $($_.Exception.Message)")
        }
        return (New-NativeOk @{ table = $table; access = $access; assigned = $true; changed = $true; saved = $false; note = 'Existing rule updated. Held in memory; call save_project, then download to the CPU.' })
    }
    try {
        # Create(PlcWatchTable watchTable, WatchAndForceTableAccess access)
        $accessEnum = [Siemens.Engineering.HW.WatchAndForceTableAccess]::$access
        $rule = $mgr.WatchtableAccessRules.Create($tableObj, $accessEnum)
        if ($null -eq $rule) { return (New-NativeFail 'engineering_rejected' "Create returned no rule for '$table'.") }
    } catch {
        $webFlags = @()
        try {
            foreach ($pair in $plcItem.GetAttributes()) { if ($pair.Name -match '(?i)web|server') { $webFlags += "$($pair.Name)=$($pair.Value)" } }
        } catch { }
        if ($webFlags.Count -eq 0) {
            try {
                $all = @($plcItem.GetAttributes() | Select-Object -First 40 | ForEach-Object { [string]$_.Name })
                $webFlags = @("no web/server attribute among: " + ($all -join ', '))
            } catch { }
        }
        $fix = 'CPU properties > Web server > General: activate the web server (HTTPS only), then compile and download before assigning a table.'
        $extra = $(if ($webFlags.Count) { ' Web-server attributes on this CPU: ' + ($webFlags -join ', ') + '.' } else { '' })
        return (New-NativeFail 'engineering_rejected' "could not assign '$table' to the web server: $($_.Exception.Message) $fix$extra")
    }
    return (New-NativeOk @{ table = $table; access = $access; assigned = $true; changed = $true; saved = $false; note = 'Held in memory. Call save_project, then download the hardware configuration so the CPU web server serves this table.' })
} $null 'project'

# tia_portal_cpu_web_enable: switch the CPU web server on/off (CPU properties >
# Web server > General > "Activate web server on this module"). This is the
# precondition for the Web API live channel: without it the CPU answers on
# no web port and no watch table can be assigned. The setting is a hardware
# configuration change: held in memory until save_project, and only the CPU
# serves it after a hardware+software download.
Register-Tool 'tia_portal_cpu_web_enable' 'Activate or deactivate the CPU web server (CPU properties > Web server > General). The web server is required by the Web API live channel (tia_portal_live_router channel=webapi) and is the precondition for tia_portal_watch_table_web_enable. Sets the Openness attribute WebserverActivate on the CPU device item. dryRun reports the current state only. After the change: save_project, compile the hardware configuration, and download hardware+software - only then does the CPU answer on the web port. HTTPS-only web server is the recommended configuration; access to the web server must also be allowed on the PROFINET interface.' @{
    type = 'object'
    properties = @{
        activate = @{ type = 'boolean'; description = 'true = activate the web server (default), false = deactivate.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to the first PLC).' }
        dryRun = @{ type = 'boolean'; description = 'Report the current state without changing it.' }
    }
    required = @()
} {
    param($envCtx, $toolArgs)
    if ($script:readOnly -and -not $toolArgs.dryRun) {
        return (New-NativeFail 'readonly' 'This tool changes the project; read-only mode forbids it.')
    }
    $activate = $true
    if ($null -ne $toolArgs.activate) { $activate = [bool]$toolArgs.activate }
    $dry = $false
    if ($null -ne $toolArgs.dryRun) { $dry = [bool]$toolArgs.dryRun }
    $proj = $null
    try { $proj = $envCtx.project } catch { }
    if ($null -eq $proj) { return (New-NativeFail 'validation_error' 'No bound project. Call bind_project first.') }
    $plcs = Get-PlcSoftwares $proj $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $plcSw = $plcs[0]
    $plcItem = $null
    foreach ($device in $proj.Devices) {
        foreach ($item in $device.DeviceItems) {
            $sw = Find-PlcSoftware $item
            if ($sw -and $sw.Name -eq $plcSw.Name) { $plcItem = $item; break }
        }
        if ($plcItem) { break }
    }
    if ($null -eq $plcItem) { return (New-NativeFail 'validation_error' 'PLC device item not found for the software container.') }
    $itemName = ''
    try { $itemName = [string]$plcItem.Name } catch { }
    $current = $null
    try { $current = $plcItem.GetAttribute('WebserverActivate') } catch {
        return (New-NativeFail 'validation_error' "cannot read WebserverActivate on '$itemName': $($_.Exception.Message)")
    }
    # OPC UA is a separate CPU feature; report its state so the operator knows
    # why that channel stays unavailable (the server needs a purchased license).
    $uaLicense = ''
    try { $uaLicense = [string]$plcItem.GetAttribute('OpcUaPurchasedLicense') } catch { }
    if ($dry) {
        return (New-NativeOk @{ deviceItem = $itemName; webServerActive = [bool]$current; opcUaPurchasedLicense = $uaLicense; dryRun = $true; changed = $false })
    }
    if ([bool]$current -eq $activate) {
        return (New-NativeOk @{ deviceItem = $itemName; webServerActive = $activate; changed = $false; note = 'already in the requested state' })
    }
    try { $plcItem.SetAttribute('WebserverActivate', [bool]$activate) } catch {
        return (New-NativeFail 'engineering_rejected' "could not set WebserverActivate on '$itemName': $($_.Exception.Message)")
    }
    $after = $null
    try { $after = [bool]$plcItem.GetAttribute('WebserverActivate') } catch { }
    return (New-NativeOk @{ deviceItem = $itemName; webServerActive = $after; previous = [bool]$current; changed = ($after -ne [bool]$current); saved = $false; opcUaPurchasedLicense = $uaLicense; note = 'Held in memory. Call save_project, compile the hardware configuration and download hardware+software so the CPU serves the web server.' })
} $null 'project'


# TIA does not export byte offsets, so they are recomputed from the exported member
# Datatype list using S7 standard-layout alignment (REAL/DWORD align to even bytes).
# tia_portal_s7_config: export DBs/UDTs and build an S7 config with nested/array offsets.
Register-Tool 'tia_portal_s7_config' 'Generate tools\s7\s7_config.json from all DBs and UDTs of the bound project. Exports SIMATIC ML for every standard-layout DB and every UDT, then uses the bundled Python helper to flatten structs, UDTs and arrays into symbolic paths with computed S7 byte/bit offsets. REQUIRES: bound project, writable output directory, Python 3. Optimized DBs are skipped and reported.' @{
    type = 'object'
    properties = @{
        plcName = @{ type = 'string'; description = 'Optional PLC name; omit to use the only PLC.' }
        configPath = @{ type = 'string'; description = 'Optional output path; default tools\s7\s7_config.json.' }
        maxArrayElements = @{ type = 'integer'; description = 'Maximum elements expanded per array (default 64).' }
    }
} {
    param($envCtx, $toolArgs)
    $proj = $envCtx.project
    if (-not $proj) { return (New-NativeFail 'environment' 'No bound project.') }
    $plcs = Get-PlcSoftwares $proj $toolArgs.plcName
    if ($plcs.Count -ne 1) { return (New-NativeFail 'validation_error' "Expected exactly one PLC, found $($plcs.Count).") }
    $plc = $plcs[0]
    $outPath = if ($toolArgs.configPath) { [string]$toolArgs.configPath } else { Join-Path $PSScriptRoot 'tools\s7\s7_config.json' }
    $helper = Join-Path $PSScriptRoot 'tools\s7\generate_config.py'
    $py = Get-Command 'python.exe' -ErrorAction SilentlyContinue
    if (-not $py) { return (New-NativeFail 'environment' 'python.exe not found on PATH.') }
    if (-not (Test-Path -LiteralPath $helper)) { return (New-NativeFail 'environment' "helper missing: $helper") }

    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('s7cfg_' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $tmp -Force)
    $warnings = New-Object System.Collections.ArrayList
    function Export-Xml($object, [string]$file) {
        $m = @($object.GetType().GetMethods('Public,Instance') | Where-Object { $_.Name -eq 'Export' -and $_.GetParameters()[0].ParameterType.Name -eq 'FileInfo' }) | Select-Object -First 1
        if (-not $m) { [void]$warnings.Add("$($object.Name): no Export method"); return }
        try {
            $fi = New-Object System.IO.FileInfo($file)
            if ($m.GetParameters().Count -eq 2) { [void]$m.Invoke($object, [object[]]@($fi.PSObject.BaseObject, [Siemens.Engineering.ExportOptions]::None)) }
            else { [void]$m.Invoke($object, [object[]]@($fi.PSObject.BaseObject, [Siemens.Engineering.ExportOptions]::None, [Siemens.Engineering.DocumentInfoOptions]::None)) }
        } catch { [void]$warnings.Add("$($object.Name): export failed: $($_.Exception.InnerException.Message)") }
    }
    try {
        $skipped = New-Object System.Collections.ArrayList
        foreach ($b in @($plc.BlockGroup.Blocks)) {
            if ($b.GetType().Name -notmatch 'DB$') { continue }
            $layout = ''; try { $layout = [string]$b.GetAttribute('MemoryLayout') } catch { }
            if ($layout -ne 'Standard') {
                [void]$skipped.Add([string]$b.Name + ': MemoryLayout=' + $layout + ' (not S7-readable)')
                continue
            }
            Export-Xml $b (Join-Path $tmp ('DB_' + [string]$b.Name + '.xml'))
        }
        foreach ($t in @($plc.TypeGroup.Types)) {
            Export-Xml $t (Join-Path $tmp ('UDT_' + [string]$t.Name + '.xml'))
        }
        $maxArr = 64; if ($toolArgs.maxArrayElements) { $maxArr = [int]$toolArgs.maxArrayElements }
        $pyArgs = @($helper, '--exports', $tmp, '--output', $outPath, '--max-array-elements', [string]$maxArr)
        if (Test-Path -LiteralPath $outPath) { $pyArgs += @('--keep', $outPath) }
        $out = & $py $pyArgs 2>&1 | Out-String
        if ($LASTEXITCODE -ne 0) { return (New-NativeFail 'runtime' "config helper failed: $out") }
        $summary = $null
        try { $summary = $out | ConvertFrom-Json } catch { }
    } finally {
        Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue
    }
    return (New-NativeOk @{
        configPath = $outPath
        variableCount = if ($summary) { [int]$summary.variables } else { $null }
        dbCount = if ($summary) { [int]$summary.dbs } else { $null }
        udtCount = if ($summary) { [int]$summary.udts } else { $null }
        skipped = if ($summary -and @($summary.skipped.PSObject.Properties).Count) { $summary.skipped } else { @($skipped) }
        warnings = @($warnings) + @(if ($summary -and $summary.warnings) { $summary.warnings } else { @() })
    })
} $null 'project'



# tia_portal_vci: thin native bridge to the upstream VCI implementation.
Register-Tool 'tia_portal_vci' 'Bridge to upstream VCI: workspaces, create, export, sync_out, sync_in, delete_mapping, delete_workspace, mappings. REQUIRES: a VCI workspace created with rootPath before export/sync; VCI status is relative to that exported workspace, so with no workspace there is no history. create/export/sync mutate the project and need save_project to persist; inconsistent F-blocks cannot be exported. TIA Project.HistoryEntries is not a change log - use tia_portal_change_log.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('workspaces','create','export','sync_out','sync_in','delete_mapping','delete_workspace','mappings'); description = 'What to do.' }
        workspaceName = @{ type = 'string'; description = 'VCI workspace name.' }
        scope = @{ type = 'array'; description = 'Optional VCI selector segments, e.g. [{"nodeType":"Device","name":"PLC_1"}].' }
        withStatus = @{ type = 'boolean'; description = 'mappings: include GetStatus evidence (slow).' }
        offset = @{ type = 'integer'; description = 'mappings: paging offset.' }
        limit = @{ type = 'integer'; description = 'mappings: 1-200 rows.' }
        rootPath = @{ type = 'string'; description = 'Workspace root directory for create/export.' }
        relativeDirectory = @{ type = 'string'; description = 'Export subdirectory inside the workspace.' }
        format = @{ type = 'string'; description = 'Export format; default SimaticML.' }
        dryRun = @{ type = 'boolean'; description = 'Preview a write without mutation.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $op = [string]$toolArgs.operation
    $ops = New-Object System.Collections.ArrayList
    $item = [ordered]@{ operationId = '1' }
    switch ($op) {
        'workspaces' { $up = 'vci_read'; [void]$ops.Add([ordered]@{ operationId = '1'; operation = 'list_workspaces' }) }
        'mappings' {
            $up = 'vci_read'
            $m = [ordered]@{ operationId = '1'; operation = 'list_mappings' }
            if ($toolArgs.workspaceName) { $m.workspaceName = [string]$toolArgs.workspaceName }
            if ($toolArgs.withStatus) { $m.withStatus = $true }
            if ($null -ne $toolArgs.offset) { $m.offset = [int]$toolArgs.offset }
            if ($null -ne $toolArgs.limit) { $m.limit = [int]$toolArgs.limit }
            if ($toolArgs.scope) { $m.scope = $toolArgs.scope }
            [void]$ops.Add($m)
        }
        'create' { $up = 'vci_write'; if (-not $toolArgs.workspaceName) { return (New-NativeFail 'validation_error' 'create needs workspaceName.') }; $i = [ordered]@{ operationId = '1'; operation = 'create_workspace'; workspaceName = [string]$toolArgs.workspaceName }; if ($toolArgs.rootPath) { $i.rootPath = [string]$toolArgs.rootPath }; [void]$ops.Add($i) }
        'export' { $up = 'vci_write'; if (-not $toolArgs.workspaceName) { return (New-NativeFail 'validation_error' 'export needs workspaceName.') }; $i = [ordered]@{ operationId = '1'; operation = 'export'; workspaceName = [string]$toolArgs.workspaceName }; if ($toolArgs.scope) { $i.scope = $toolArgs.scope }; if ($toolArgs.rootPath) { $i.rootPath = [string]$toolArgs.rootPath }; if ($toolArgs.relativeDirectory) { $i.relativeDirectory = [string]$toolArgs.relativeDirectory }; if ($toolArgs.format) { $i.format = [string]$toolArgs.format }; [void]$ops.Add($i) }
        'sync_out' { $up = 'vci_write'; $i = [ordered]@{ operationId = '1'; operation = 'sync_to_workspace'; workspaceName = [string]$toolArgs.workspaceName }; if ($toolArgs.scope) { $i.scope = $toolArgs.scope }; [void]$ops.Add($i) }
        'sync_in' { $up = 'vci_write'; $i = [ordered]@{ operationId = '1'; operation = 'sync_to_project'; workspaceName = [string]$toolArgs.workspaceName }; if ($toolArgs.scope) { $i.scope = $toolArgs.scope }; [void]$ops.Add($i) }
        'delete_mapping' { $up = 'vci_write'; $i = [ordered]@{ operationId = '1'; operation = 'delete_mapping'; workspaceName = [string]$toolArgs.workspaceName }; if ($toolArgs.scope) { $i.scope = $toolArgs.scope }; [void]$ops.Add($i) }
        'delete_workspace' { $up = 'vci_write'; $i = [ordered]@{ operationId = '1'; operation = 'delete_workspace'; workspaceName = [string]$toolArgs.workspaceName }; [void]$ops.Add($i) }
        default { return (New-NativeFail 'validation_error' "unknown operation '$op'.") }
    }
    $args = @{ operations = @($ops) }
    if ($up -eq 'vci_write' -and $toolArgs.dryRun) { $args.dryRun = $true }
    return (Invoke-UpstreamTool $up $args)
} $null 'project'


# tia_portal_change_log: project baselines with content hashes and diff/list.
Register-Tool 'tia_portal_change_log' 'Record a full baseline of the bound TIA project and diff the current project against it: baseline, diff, list. REQUIRES: only a bound project and a writable change_log directory; no special project settings. Tracks project structure (blocks, tag/watch tables, device config), NOT live process values - use tia_portal_s7_debug snapshot for those. Nothing is recorded automatically: call baseline before changes and diff after, or read the automatic action journal with operation=journal.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('baseline','diff','list','journal'); description = 'What to do.' }
        label = @{ type = 'string'; description = 'Optional short label for a new baseline.' }
        baseline = @{ type = 'string'; description = 'Baseline folder name for diff; default newest.' }
        limit = @{ type = 'integer'; description = 'Maximum rows to return for list/journal.' }
        offset = @{ type = 'integer'; description = 'Skip this many rows for list/journal.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $proj = $envCtx.project
    if (-not $proj) { return (New-NativeFail 'environment' 'No bound project.') }
    $root = Join-Path $PSScriptRoot 'change_log'
    $slug = [regex]::Replace($proj.Name, '[^A-Za-z0-9_-]', '_')
    $projDir = Join-Path $root $slug
    $op = [string]$toolArgs.operation

    function Get-Sha256([byte[]]$bytes) {
        $sha = [System.Security.Cryptography.SHA256]::Create()
        try { return ([BitConverter]::ToString($sha.ComputeHash($bytes)) -replace '-', '').ToLowerInvariant() }
        finally { $sha.Dispose() }
    }
    function Get-AttributeSnapshot($object) {
        $snap = [ordered]@{}
        try {
            foreach ($info in @($object.GetAttributeInfos())) {
                $n = [string]$info.Name
                $v = ''; try { $v = [string]$object.GetAttribute($n) } catch { $v = '<err>' }
                if ($v.Length -gt 300) { $v = $v.Substring(0, 300) }
                if ($n -match '^(CompileDate|DownloadDate|ModifiedDate|LastModified|CodeModifiedDate|CreationDate|CreationTime|ParameterModified|StructureModified|DateTime|InterfaceModifiedDate)$') { continue }
                $snap[$n] = $v
            }
        } catch { }
        return ($snap | ConvertTo-Json -Compress -Depth 5)
    }
    function Add-Record($objects, [string]$id, [string]$type, [string]$name, [string]$path, $object, [string]$filesDir) {
        $rec = [ordered]@{ id = $id; type = $type; name = $name; path = $path; hash = ''; file = ''; bytes = 0; error = '' }
        try {
            $mExp = @($object.GetType().GetMethods('Public,Instance') | Where-Object { $_.Name -eq 'Export' -and $_.GetParameters().Count -ge 1 -and $_.GetParameters()[0].ParameterType.Name -eq 'FileInfo' }) | Select-Object -First 1
            if ($mExp) {
                $fname = [regex]::Replace($id, '[^A-Za-z0-9_.-]', '_') + '.xml'
                $file = Join-Path $filesDir $fname
                $fi = New-Object System.IO.FileInfo($file)
                if ($mExp.GetParameters().Count -eq 2) { [void]$mExp.Invoke($object, [object[]]@($fi.PSObject.BaseObject, [Siemens.Engineering.ExportOptions]::None)) }
                else { [void]$mExp.Invoke($object, [object[]]@($fi.PSObject.BaseObject, [Siemens.Engineering.ExportOptions]::None, [Siemens.Engineering.DocumentInfoOptions]::None)) }
                $bytes = [IO.File]::ReadAllBytes($file)
                $text = [IO.File]::ReadAllText($file)
                $norm = [regex]::Replace($text, '(?s)<DocumentInfo\b.*?</DocumentInfo>', '')
                $norm = [regex]::Replace($norm, '\sID="\d+"', '')
                $norm = $norm -replace "`r`n", "`n"
                $rec.hash = Get-Sha256 ([Text.Encoding]::UTF8.GetBytes($norm)); $rec.bytes = $bytes.Length; $rec.file = $fname
            } else {
                $bytes = [Text.Encoding]::UTF8.GetBytes((Get-AttributeSnapshot $object))
                $rec.hash = Get-Sha256 $bytes; $rec.bytes = $bytes.Length
            }
        } catch {
            $rec.error = [string]$_.Exception.InnerException.Message
            $bytes = [Text.Encoding]::UTF8.GetBytes((Get-AttributeSnapshot $object) + '|' + $rec.error)
            $rec.hash = Get-Sha256 $bytes
        }
        [void]$objects.Add($rec)
    }
    function Walk-Blocks($group, [string]$prefix, $objects, [string]$filesDir, [string]$plcName) {
        if ($null -eq $group) { return }
        foreach ($b in @($group.Blocks)) {
            $nm = [string]$b.Name
            $bid = "$plcName/Blocks$prefix/$nm"
            Add-Record $objects ("Block/" + $bid) $b.GetType().Name $nm $bid $b $filesDir
        }
        foreach ($g in @($group.Groups)) { Walk-Blocks $g "$prefix/$($g.Name)" $objects $filesDir $plcName }
    }
    function Collect-Current([string]$filesDir) {
        $objects = New-Object System.Collections.ArrayList
        Add-Record $objects 'Project' $proj.GetType().Name ([string]$proj.Name) 'Project' $proj $filesDir
        foreach ($d in @($proj.Devices)) {
            $dn = [string]$d.Name
            Add-Record $objects "Device/$dn" $d.GetType().Name $dn "Device/$dn" $d $filesDir
            foreach ($di in @($d.DeviceItems)) {
                $in = [string]$di.Name
                Add-Record $objects "Device/$dn/$in" $di.GetType().Name $in "Device/$dn/$in" $di $filesDir
            }
        }
        foreach ($d in $proj.Devices) {
            foreach ($di in $d.DeviceItems) {
                $sc = $null
                try { $gm = $di.GetType().GetMethods() | Where-Object { $_.Name -eq 'GetService' -and $_.IsGenericMethodDefinition } | Select-Object -First 1; if ($gm) { $sc = $gm.MakeGenericMethod([Siemens.Engineering.HW.Features.SoftwareContainer]).Invoke($di, @()) } } catch { }
                if (-not $sc -or -not ($sc.Software -is [Siemens.Engineering.SW.PlcSoftware])) { continue }
                $plc = $sc.Software; $pn = [string]$plc.Name
                Walk-Blocks $plc.BlockGroup '' $objects $filesDir $pn
                foreach ($t in @($plc.TagTableGroup.TagTables)) { Add-Record $objects "TagTable/$pn/$($t.Name)" $t.GetType().Name ([string]$t.Name) "$pn/TagTables/$($t.Name)" $t $filesDir }
                foreach ($t in @($plc.WatchAndForceTableGroup.WatchTables)) { Add-Record $objects "WatchTable/$pn/$($t.Name)" $t.GetType().Name ([string]$t.Name) "$pn/WatchTables/$($t.Name)" $t $filesDir }
                foreach ($t in @($plc.WatchAndForceTableGroup.ForceTables)) { Add-Record $objects "ForceTable/$pn/$($t.Name)" $t.GetType().Name ([string]$t.Name) "$pn/ForceTables/$($t.Name)" $t $filesDir }
            }
        }
        return $objects
    }

    if ($op -eq 'list') {
        if (-not (Test-Path -LiteralPath $projDir)) { return (New-NativeOk @{ baselines = @() }) }
        $items = @()
        foreach ($dir in @(Get-ChildItem -LiteralPath $projDir -Directory | Sort-Object Name -Descending)) {
            $mf = Join-Path $dir.FullName 'manifest.json'
            if (-not (Test-Path -LiteralPath $mf)) { continue }
            $m = Get-Content -LiteralPath $mf -Raw | ConvertFrom-Json
            $items += [ordered]@{ name = $dir.Name; generatedAt = $m.generatedAt; label = $m.label; objectCount = @($m.objects).Count; path = $dir.FullName }
        }
        $off = 0; if ($toolArgs.offset) { $off = [int]$toolArgs.offset }
$lim = 0; if ($toolArgs.limit) { $lim = [int]$toolArgs.limit }
$page = @($items | Select-Object -Skip $off)
if ($lim -gt 0) { $page = @($page | Select-Object -First $lim) }
return (New-NativeOk @{ total = @($items).Count; offset = $off; limit = $lim; returned = $page.Count; truncated = ($off + $page.Count -lt @($items).Count); baselines = $page })
    }

    if ($op -eq 'journal') {
        $journal = Join-Path $projDir 'journal.jsonl'
        $entries = @()
        if (Test-Path -LiteralPath $journal) {
            foreach ($line in @(Get-Content -LiteralPath $journal)) {
                try { $entries += ($line | ConvertFrom-Json) } catch { }
            }
        }
        $allEntries = @($entries)
$off = 0; if ($toolArgs.offset) { $off = [int]$toolArgs.offset }
$lim = 0; if ($toolArgs.limit) { $lim = [int]$toolArgs.limit }
$page = @($allEntries | Select-Object -Skip $off)
if ($lim -gt 0) { $page = @($page | Select-Object -First $lim) }
return (New-NativeOk @{ journalPath = $journal; total = $allEntries.Count; offset = $off; limit = $lim; returned = $page.Count; truncated = ($off + $page.Count -lt $allEntries.Count); entries = $page })
    }
    if ($op -eq 'baseline') {
        $stamp = [DateTime]::Now.ToString('yyyyMMdd-HHmmss')
        $label = if ($toolArgs.label) { [regex]::Replace([string]$toolArgs.label, '[^A-Za-z0-9_-]', '_') } else { 'auto' }
        $dir = Join-Path $projDir "$stamp-$label"
        $filesDir = Join-Path $dir 'files'
        [void](New-Item -ItemType Directory -Path $filesDir -Force)
        $objects = Collect-Current $filesDir
        $manifest = [ordered]@{ generatedAt = [DateTime]::Now.ToString('o'); label = [string]$toolArgs.label; projectPath = [string]$proj.Path.FullName; objectCount = $objects.Count; objects = @($objects) }
        $json = $manifest | ConvertTo-Json -Depth 10
        [IO.File]::WriteAllText((Join-Path $dir 'manifest.json'), $json, (New-Object System.Text.UTF8Encoding($false)))
        $errs = @($objects | Where-Object { $_.error })
        return (New-NativeOk @{ baseline = (Split-Path $dir -Leaf); objectCount = $objects.Count; errorCount = $errs.Count; errors = @($errs | Select-Object -First 10 | ForEach-Object { "$($_.path): $($_.error)" }) })
    }

    # diff
    $selected = $null
    if ($toolArgs.baseline) {
        $selected = @(Get-ChildItem -LiteralPath $projDir -Directory -ErrorAction SilentlyContinue | Where-Object { $_.Name -like ("*" + [string]$toolArgs.baseline + "*") } | Sort-Object Name -Descending | Select-Object -First 1)
    } else {
        $selected = @(Get-ChildItem -LiteralPath $projDir -Directory -ErrorAction SilentlyContinue | Sort-Object Name -Descending | Select-Object -First 1)
    }
    if (-not $selected -or $selected.Count -eq 0) { return (New-NativeFail 'validation_error' 'No baseline found; run operation=baseline first.') }
    $old = Get-Content -LiteralPath (Join-Path $selected[0].FullName 'manifest.json') -Raw | ConvertFrom-Json
    $tmp = Join-Path ([IO.Path]::GetTempPath()) ('chg_' + [guid]::NewGuid().ToString('N'))
    [void](New-Item -ItemType Directory -Path $tmp)
    try { $cur = Collect-Current $tmp } finally { Remove-Item $tmp -Recurse -Force -ErrorAction SilentlyContinue }
    $oldMap = @{}; foreach ($o in @($old.objects)) { $oldMap[[string]$o.id] = $o }
    $newMap = @{}; foreach ($o in @($cur)) { $newMap[[string]$o.id] = $o }
    $added = @(); $removed = @(); $modified = @()
    foreach ($id in $newMap.Keys) {
        if (-not $oldMap.ContainsKey($id)) { $added += [ordered]@{ id = $id; type = $newMap[$id].type; path = $newMap[$id].path; hash = $newMap[$id].hash } }
        elseif ($oldMap[$id].hash -ne $newMap[$id].hash) { $modified += [ordered]@{ id = $id; type = $newMap[$id].type; path = $newMap[$id].path; oldHash = $oldMap[$id].hash; newHash = $newMap[$id].hash; oldFile = $oldMap[$id].file; newFile = $newMap[$id].file } }
    }
    foreach ($id in $oldMap.Keys) { if (-not $newMap.ContainsKey($id)) { $removed += [ordered]@{ id = $id; type = $oldMap[$id].type; path = $oldMap[$id].path; hash = $oldMap[$id].hash } } }
    return (New-NativeOk @{ baseline = $selected[0].Name; baselineGeneratedAt = $old.generatedAt; counts = [ordered]@{ added = $added.Count; removed = $removed.Count; modified = $modified.Count }; added = @($added); removed = @($removed); modified = @($modified) })
} $null 'project'


# tia_portal_preflight: one checklist covering environment, tooling and tool preconditions.
Register-Tool 'tia_portal_preflight' 'Run a general preflight for the MCP server and the bound project. Combines the S7 doctor checks with Python/vendored-client availability, config validity, write policy, allowed projects, TIA processes, journal directory writability, upstream tool availability and unsaved changes. Returns ok plus a check list with detail and fix for every failure.' @{
    type = 'object'
    properties = @{
        includeS7 = @{ type = 'boolean'; description = 'Include the S7/TIA-specific doctor checks (default true).' }
    }
} {
    param($envCtx, $toolArgs)
    $checks = New-Object System.Collections.ArrayList
    function Add-Pre([string]$name, [bool]$ok, [string]$detail, [string]$fix) {
        [void]$checks.Add([ordered]@{ check = $name; ok = $ok; detail = $detail; fix = $fix })
    }

    # Reuse the proven S7 doctor instead of duplicating its checks.
    $wantS7 = $true
    if ($null -ne $toolArgs.includeS7) { $wantS7 = [bool]$toolArgs.includeS7 }
    if ($wantS7 -and $script:tools.ContainsKey('tia_portal_s7_debug')) {
        try {
            $ctxForDoctor = $envCtx
            if (-not $ctxForDoctor -or -not $ctxForDoctor.project) {
                try { $bound = Connect-Project; if ($bound) { $ctxForDoctor = $bound } } catch { }
            }
            $docJson = & $script:tools['tia_portal_s7_debug'].handler $ctxForDoctor @{ operation = 'doctor' }
            $doc = $docJson | ConvertFrom-Json
            foreach ($c in @($doc.result.checks)) {
                Add-Pre ("s7." + [string]$c.check) ([bool]$c.ok) ([string]$c.detail) ([string]$c.fix)
            }
        } catch { Add-Pre 's7.doctor' $false "doctor call failed: $($_.Exception.Message)" 'Check the S7 tool installation' }
    }

    $py = Get-Command 'python.exe' -ErrorAction SilentlyContinue
    Add-Pre 'python' ($null -ne $py) "python.exe: $(if ($py) { $py.Source } else { 'not on PATH' })" 'Install Python 3 or add it to PATH'
    $client = Join-Path $PSScriptRoot 'tools\s7\s7_debug.py'
    Add-Pre 's7_client' (Test-Path -LiteralPath $client) "client: $client" 'Reinstall the packaged tools\s7 folder'
    $snap7 = Join-Path $PSScriptRoot 'tools\s7\snap7'
    Add-Pre 'snap7_vendored' (Test-Path -LiteralPath $snap7) "vendored package: $snap7" 'Reinstall the packaged tools\s7 folder'
    $cfgPath = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
    $cfg = $null
    if (Test-Path -LiteralPath $cfgPath) { try { $cfg = Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json } catch { } }
    Add-Pre 's7_config_valid' ($null -ne $cfg) "config: $cfgPath" 'Run tia_portal_s7_config or repair s7_config.json'
    $ip = if ($cfg -and $cfg.plc_ip) { [string]$cfg.plc_ip } else { '' }
    Add-Pre 'plc_ip_configured' ([bool]$ip) "plc_ip=$ip" 'Run tia_portal_s7_debug setip <ip>'
    $allowed = @()
    if ($cfg -and $cfg.allow_write) { $allowed = @($cfg.allow_write) }
    Add-Pre 'write_allowlist' ($allowed.Count -gt 0) "allow_write contains $($allowed.Count) variable(s); real writes are DENIED" 'Add reviewed variable names to allow_write in s7_config.json before writing'

    try {
        $allowedProjects = @(Get-AllowedProjects)
        Add-Pre 'allowed_projects' ($allowedProjects.Count -gt 0) "allowed projects: $($allowedProjects.Count)" 'Add the .ap21 path to allowed_projects.json'
    } catch { Add-Pre 'allowed_projects' $false 'cannot read allowlist' 'Check allowed_projects.json' }

    $portals = @()
    try { $portals = @([Siemens.Engineering.TiaPortal]::GetProcesses()) } catch { }
    Add-Pre 'tia_process' ($portals.Count -gt 0) "TIA Portal processes: $($portals.Count)" 'Start TIA Portal and open the allowed project'

    $proj = $null; try { $proj = $envCtx.project } catch { }
    if (-not $proj -and $ctxForDoctor) { $proj = $ctxForDoctor.project }
    if ($proj) {
        $modified = $false; try { $modified = [bool]$proj.IsModified } catch { }
        Add-Pre 'project_saved' (-not $modified) "project modified in memory: $modified" 'Call tia_portal_save before leaving'
    }

    $journalDir = Join-Path $PSScriptRoot 'change_log'
    $writable = $false
    try {
        if (-not (Test-Path -LiteralPath $journalDir)) { [void](New-Item -ItemType Directory -Path $journalDir -Force) }
        $tmp = Join-Path $journalDir ('.probe_' + [guid]::NewGuid().ToString('N'))
        [IO.File]::WriteAllText($tmp, '', (New-Object System.Text.UTF8Encoding($false)))
        Remove-Item -LiteralPath $tmp -Force
        $writable = $true
    } catch { }
    Add-Pre 'journal_writable' $writable "change_log directory writable: $writable" 'Grant write permission to the MCP folder'

    $upCount = 0
    foreach ($t in $script:tools.Values) { if ($t.upstream) { $upCount++ } }
    Add-Pre 'upstream_tools' ($upCount -gt 0) "upstream tools merged: $upCount" 'Check the bundled upstream server and verify.ps1'

    $ok = @($checks | Where-Object { -not $_.ok }).Count -eq 0
    return (New-NativeOk @{ ok = $ok; failed = @($checks | Where-Object { -not $_.ok }).Count; checks = @($checks) })
} $null 'none'


# tia_portal_session: compact session state + explicit rebind after TIA restarts.
Register-Tool 'tia_portal_session' 'Report MCP session state (TIA processes, bound project, unsaved flag, last save, S7 target, last journal entry, tool count) or rebind to the running TIA Portal by allowed project path.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('status','rebind'); description = 'status (default) or rebind.' }
    }
} {
    param($envCtx, $toolArgs)
    $op = 'status'
    if ($toolArgs.operation) { $op = [string]$toolArgs.operation }
    if ($op -eq 'rebind') {
        try {
            $ctx = Connect-Project
            $p = $ctx.project
            $ppNow = [string]$p.Path.FullName
            $pidNow = 0
            foreach ($procNow in @([Siemens.Engineering.TiaPortal]::GetProcesses())) {
                try { if ([string]$procNow.ProjectPath.FullName -eq $ppNow) { $pidNow = [int]$procNow.Id; break } } catch { }
            }
            return (New-NativeOk @{ rebound = $true; projectName = [string]$p.Name; projectPath = $ppNow; portalProcessId = $pidNow })
        } catch { return (New-NativeFail 'environment' "rebind failed: $($_.Exception.Message)") }
    }

    $portals = @()
    foreach ($proc in @([Siemens.Engineering.TiaPortal]::GetProcesses())) {
        $pp = ''; try { $pp = [string]$proc.ProjectPath.FullName } catch { }
        $resp = $null; try { $resp = [bool](Get-Process -Id $proc.Id -ErrorAction SilentlyContinue).Responding } catch { }
        $portals += [ordered]@{ processId = [int]$proc.Id; projectPath = $pp; responding = $resp }
    }
    $proj = $null; try { $proj = $envCtx.project } catch { }
    if (-not $proj) { try { $ctxNow = Connect-Project; $proj = $ctxNow.project } catch { } }
    $info = [ordered]@{ toolCount = $script:tools.Count; portals = $portals; projectName = $null; projectPath = $null; allowed = $false; modified = $null; lastWriteTime = $null; s7Ip = $null; lastJournalEntry = $null }
    if ($proj) {
        $pp = [string]$proj.Path.FullName
        $info.projectName = [string]$proj.Name
        $info.projectPath = $pp
        try { $info.allowed = [bool](Test-AllowedProject $pp) } catch { }
        try { $info.modified = [bool]$proj.IsModified } catch { }
        try { $info.lastWriteTime = [string](Get-Item -LiteralPath $pp).LastWriteTime.ToString('o') } catch { }
        $slug = [regex]::Replace([IO.Path]::GetFileNameWithoutExtension($pp), '[^A-Za-z0-9_-]', '_')
        $journal = Join-Path $PSScriptRoot "change_log\$slug\journal.jsonl"
        if (Test-Path -LiteralPath $journal) {
            $lines = @(Get-Content -LiteralPath $journal)
            if ($lines.Count) { try { $info.lastJournalEntry = [string](($lines[-1] | ConvertFrom-Json).timestamp) } catch { } }
        }
    }
    $cfgPath = Join-Path $PSScriptRoot 'tools\s7\s7_config.json'
    if (Test-Path -LiteralPath $cfgPath) { try { $info.s7Ip = [string]((Get-Content -LiteralPath $cfgPath -Raw | ConvertFrom-Json).plc_ip) } catch { } }
    return (New-NativeOk $info)
} $null 'none'

# tia_portal_password_status: report whether a PLC password is stored for the bound
# project, and whether it can be decrypted. Never returns the password itself.
Register-Tool 'tia_portal_password_status' 'Report whether a PLC configuration password is stored (encrypted) for the bound project and whether it is readable. Never reveals the password.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $path = ''
    try { $path = [string]$envCtx.project.Path.FullName } catch { }
    if (-not $path) { return (New-NativeFail 'environment' 'No bound project.') }
    Add-Type -AssemblyName System.Security
    $doc = $null
    try { if (Test-Path -LiteralPath $SecretsPath) { $doc = Get-Content -LiteralPath $SecretsPath -Raw | ConvertFrom-Json } } catch { }
    $key = Get-SecretKey $path
    $entry = $null
    if ($doc -and $doc.projects) { $entry = @($doc.projects.PSObject.Properties | Where-Object { $_.Name -eq $key }) | Select-Object -First 1 }
    $sec = Get-StoredProjectPassword $path
    return (New-NativeOk @{
        project        = $path
        configured     = ($null -ne $entry)
        decryptable    = ($null -ne $sec)
        updatedAt      = $(if ($entry) { [string]$entry.Value.updatedAt } else { $null })
        store          = $SecretsPath
        hint           = $(if ($null -eq $sec) { 'Set it in the dashboard > PLC configuration passwords.' } else { $null })
    })
} $null 'project'

# tia_portal_attr_read: attributes of a project/device/device-item by tree path
Register-Tool 'tia_portal_attr_read' 'Read all attributes of the project, a device, or a device item. path: ["Project"] or ["DeviceName","DeviceItemName",...].' @{
    type = 'object'
    properties = @{
        path = @{ type = 'array'; items = @{ type = 'string' }; description = 'Tree path: ["Project"], or device name followed by nested device item names.' }
    }
    required = @('path')
} {
    param($envCtx, $toolArgs)
    $segments = @($toolArgs.path | ForEach-Object { [string]$_ })
    if ($segments.Count -eq 0) { return (New-NativeFail 'validation_error' 'path must contain at least one segment.') }
    $obj = $null
    if ($segments.Count -eq 1 -and $segments[0] -eq 'Project') { $obj = $envCtx.project }
    else {
        $dev = @($envCtx.project.Devices | Where-Object { $_.Name -eq $segments[0] }) | Select-Object -First 1
        if (-not $dev) { return (New-NativeFail 'validation_error' "device '$($segments[0])' not found.") }
        $obj = $dev
        for ($i = 1; $i -lt $segments.Count; $i++) {
            $next = @($obj.DeviceItems | Where-Object { $_.Name -eq $segments[$i] }) | Select-Object -First 1
            if (-not $next) { return (New-NativeFail 'validation_error' "device item '$($segments[$i])' not found under '$($segments[$i-1])'.") }
            $obj = $next
        }
    }
    return (New-NativeOk @{ path = ($segments -join ' / '); type = $obj.GetType().FullName; attributes = (Get-AttributeMap $obj) })
} $null 'project'

# tia_portal_library_list: project library types/master copies + global libraries
Register-Tool 'tia_portal_library_list' 'List the project library (types and master copies) and the open global libraries.' @{
    type = 'object'
    properties = @{
        includeGlobal = @{ type = 'boolean'; description = 'Include global libraries (default true).' }
    }
} {
    param($envCtx, $toolArgs)
    $lib = $envCtx.project.ProjectLibrary
    $types = @(); $copies = @()
    try { $types = Get-LibraryTypeTree $lib.TypeFolder } catch { }
    try { $copies = Get-MasterCopyTree $lib.MasterCopyFolder } catch { }
    $globals = @()
    $includeGlobal = $true
    if ($null -ne $toolArgs.includeGlobal) { $includeGlobal = [bool]$toolArgs.includeGlobal }
    if ($includeGlobal) {
        try {
            foreach ($g in $envCtx.tia.GlobalLibraries) {
                $globals += @{ name = [string]$g.Name; path = [string]$g.Path; isOpen = [bool]$g.IsOpen; kind = [string]$g.LibraryType }
            }
        } catch { }
    }
    return (New-NativeOk @{ projectTypes = $types; masterCopies = $copies; globalLibraries = $globals })
} $null 'project'

# tia_portal_cax_export: export the project or one device as CAx
Register-Tool 'tia_portal_cax_export' 'Export the bound project (or one device) as a CAx file (am2007) into a folder inside the workspace root.' @{
    type = 'object'
    properties = @{
        destFile = @{ type = 'string'; description = 'Destination .aml/.zip file path (inside the workspace root).' }
        scope = @{ type = 'string'; enum = @('project', 'device'); description = 'project (default) or device.' }
        deviceName = @{ type = 'string'; description = 'Device name when scope=device.' }
    }
    required = @('destFile')
} {
    param($envCtx, $toolArgs)
    $full = Assert-UnderRoot $toolArgs.destFile 'destFile'
    $parent = Split-Path $full -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
    $cax = Invoke-GetService $envCtx.project ([Siemens.Engineering.Cax.CaxProvider])
    if (-not $cax) { return (New-NativeFail 'environment' 'CaxProvider service is not available on this project.') }
    $file = New-Object System.IO.FileInfo($full)
    $scope = 'project'
    if ($toolArgs.scope) { $scope = [string]$toolArgs.scope }
    if ($scope -eq 'device') {
        if (-not $toolArgs.deviceName) { return (New-NativeFail 'validation_error' 'deviceName is required when scope=device.') }
        $dev = @($envCtx.project.Devices | Where-Object { $_.Name -eq $toolArgs.deviceName }) | Select-Object -First 1
        if (-not $dev) { return (New-NativeFail 'validation_error' "device '$($toolArgs.deviceName)' not found.") }
        [void]$cax.Export($dev, $file)
    } else {
        [void]$cax.Export($envCtx.project, $file)
    }
    return (New-NativeOk @{ file = $full; sizeBytes = $file.Length; scope = $scope })
} $null 'project'

# tia_portal_settings_list: TIA Portal settings tree
Register-Tool 'tia_portal_settings_list' 'List the TIA Portal settings folders and values (read-only).' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $folders = @()
    foreach ($f in $envCtx.tia.SettingsFolders) { $folders += (Get-SettingsTree $f 0) }
    return (New-NativeOk @{ folders = $folders })
} $null 'project'

# tia_portal_screen_item_write: create/set/delete screen items on a Unified screen
Register-Tool 'tia_portal_screen_item_write' 'Create, configure or delete items on a Unified HMI screen. operations: create {itemName,itemType,attributes}, set {itemName,attributes}, delete {itemName}.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string'; description = 'Target screen name (e.g. MotorOverview).' }
        operations = @{
            type = 'array'
            items = @{
                type = 'object'
                properties = @{
                    operationId = @{ type = 'string' }
                    operation = @{ type = 'string'; enum = @('create', 'set', 'delete') }
                    itemName = @{ type = 'string' }
                    itemType = @{ type = 'string'; enum = @('rectangle', 'circle', 'text', 'button', 'iofield', 'bar') }
                    attributes = @{ type = 'object'; description = 'Attribute name -> value. Colors as #RRGGBB; enums by name.' }
                }
                required = @('operation', 'itemName')
            }
        }
    }
    required = @('screenName', 'operations')
} {
    param($envCtx, $toolArgs)
    $screen = Find-HmiScreenRecursive $envCtx.hmi ([string]$toolArgs.screenName) 0
    if (-not $screen) { return (New-NativeFail 'validation_error' "screen '$($toolArgs.screenName)' not found.") }
    $asm = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Siemens.Engineering.WinCCUnified' } | Select-Object -First 1
    $results = @()
    $applied = 0
    foreach ($op in @($toolArgs.operations)) {
        $opId = [string]$op.operationId
        try {
            $name = [string]$op.itemName
            if ([string]::IsNullOrWhiteSpace($name)) { throw "itemName is required." }
            $item = @($screen.ScreenItems | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
            switch ([string]$op.operation) {
                'create' {
                    if ($item) { throw "item '$name' already exists." }
                    $typeKey = [string]$op.itemType
                    if (-not $script:itemTypes.ContainsKey($typeKey)) { throw "itemType '$typeKey' is not supported (rectangle, circle, text, button, iofield, bar)." }
                    $type = $asm.GetType($script:itemTypes[$typeKey])
                    if (-not $type) { throw "type '$($script:itemTypes[$typeKey])' not found in WinCCUnified." }
                    $item = Get-OrCreateItem $screen $type $name
                    $results += @{ operationId = $opId; operation = 'create'; item = $name; status = 'created' }
                }
                'set' {
                    if (-not $item) { throw "item '$name' not found on screen '$($screen.Name)'." }
                    $results += @{ operationId = $opId; operation = 'set'; item = $name; status = 'ok' }
                }
                'delete' {
                    # Landmine: Openness Delete() on a Unified screen item has hung TIA for
                    # 180s+ on this machine. Kept, but only reachable with an explicit opt-in.
                    if ($env:TIA_MCP_ALLOW_SCREEN_ITEM_DELETE -ne '1') {
                        throw "screen item delete is disabled because Openness Delete() on HMI Unified screen items has hung TIA Portal. Set the environment variable TIA_MCP_ALLOW_SCREEN_ITEM_DELETE=1 to enable it at your own risk."
                    }
                    if (-not $item) { throw "item '$name' not found on screen '$($screen.Name)'." }
                    $item.Delete()
                    $results += @{ operationId = $opId; operation = 'delete'; item = $name; status = 'deleted' }
                    $applied++
                    continue
                }
                default { throw "operation '$($op.operation)' is not supported (create, set, delete)." }
            }
            if ($op.attributes) {
                foreach ($p in $op.attributes.PSObject.Properties) {
                    $attrName = [string]$p.Name
                    # Multilingual text is a property, not an Openness attribute.
                    if ($attrName -eq '__text') { Set-HmiText $item.Text ([string]$p.Value); continue }
                    if ($attrName -match 'ColorMapping|ProcessValue|Script|Dynamization') { throw "attribute '$attrName' is blocked for safety." }
                    $val = Convert-AttrValue $item $attrName $p.Value
                    $item.SetAttribute($attrName, $val)
                }
            }
            $applied++
        } catch {
            $results += @{ operationId = $opId; operation = [string]$op.operation; item = [string]$op.itemName; status = 'failed'; message = $_.Exception.Message }
            return (New-NativeFail 'validation_error' "operation '$opId' failed: $($_.Exception.Message)")
        }
    }
    # Deliberately NOT saved: persistence is the caller's decision (save_project).
    return (New-NativeOk @{ screen = [string]$screen.Name; operations = $results; saved = $false; note = 'Changes are held in memory. Call save_project to persist them.' })
} $null 'hmi'

# tia_portal_hmi_dynamization_write: narrowly scoped fix for one screen item dynamization.
Register-Tool 'tia_portal_hmi_dynamization_write' 'Set Tag/PlcTag on a Unified screen item TagDynamization, or ScriptCode on a ScriptDynamization, identified by screenName + itemName + propertyName. Changes are held in memory until save_project.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string' }
        itemName = @{ type = 'string' }
        propertyName = @{ type = 'string'; description = 'Dynamized property, e.g. ProcessValue or BackColor.' }
        tag = @{ type = @('string', 'null'); description = 'New HMI tag name for a TagDynamization.' }
        plcTag = @{ type = @('string', 'null'); description = 'New PLC tag path for a TagDynamization.' }
        scriptCode = @{ type = @('string', 'null'); description = 'New script body for a ScriptDynamization.' }
    }
    required = @('screenName', 'itemName', 'propertyName')
} {
    param($envCtx, $toolArgs)
    $screen = Find-HmiScreenRecursive $envCtx.hmi ([string]$toolArgs.screenName) 0
    if (-not $screen) { return (New-NativeFail 'validation_error' "screen '$($toolArgs.screenName)' not found.") }
    $item = @($screen.ScreenItems | Where-Object { $_.Name -eq $toolArgs.itemName }) | Select-Object -First 1
    if (-not $item) { return (New-NativeFail 'validation_error' "item '$($toolArgs.itemName)' not found.") }
    $dynamizations = @($item.Dynamizations)
    $dyn = $dynamizations | Where-Object { [string]$_.GetAttribute('PropertyName') -eq [string]$toolArgs.propertyName } | Select-Object -First 1
    if (-not $dyn) { return (New-NativeFail 'validation_error' "dynamization for '$($toolArgs.propertyName)' not found.") }
    $applied = @()
    try {
        if ($toolArgs.tag) {
            $dyn.SetAttribute('Tag', [string]$toolArgs.tag)
            $applied += 'Tag'
        }
        if ($toolArgs.plcTag) {
            $dyn.SetAttribute('PlcTag', [string]$toolArgs.plcTag)
            $applied += 'PlcTag'
        }
        if ($null -ne $toolArgs.scriptCode) {
            try { $dyn.SetAttribute('ScriptCode', [string]$toolArgs.scriptCode) }
            catch { $dyn.ScriptCode = [string]$toolArgs.scriptCode }
            $applied += 'ScriptCode'
        }
    } catch {
        return (New-NativeFail 'engineering_rejected' $_.Exception.Message)
    }
    return (New-NativeOk @{ screen = [string]$screen.Name; item = [string]$item.Name; property = [string]$toolArgs.propertyName; applied = $applied; saved = $false })
} $null 'hmi'

# tia_portal_plc_type_export: export one PLC data type as XML (read-only).
Register-Tool 'tia_portal_plc_type_export' 'Read-only: export one PLC controller data type to an XML file inside the workspace root.' @{
    type = 'object'
    properties = @{
        typeName = @{ type = 'string' }
        destFile = @{ type = 'string' }
    }
    required = @('typeName', 'destFile')
} {
    param($envCtx, $toolArgs)
    $full = Assert-UnderRoot $toolArgs.destFile 'destFile'
    $plcs = Get-PlcSoftwares $envCtx.project $null
    $t = $null
    foreach ($g in @($plcs[0].TypeGroup.Groups)) {
        foreach ($x in @($g.Types)) { if ($x.Name -eq [string]$toolArgs.typeName) { $t = $x; break } }
        if ($t) { break }
    }
    if (-not $t) { foreach ($x in @($plcs[0].TypeGroup.Types)) { if ($x.Name -eq [string]$toolArgs.typeName) { $t = $x; break } } }
    if (-not $t) { return (New-NativeFail 'validation_error' "type '$($toolArgs.typeName)' not found.") }
    $t.Export((New-Object System.IO.FileInfo($full)))
    return (New-NativeOk @{ type = $t.Name; file = $full; sizeBytes = (Get-Item $full).Length })
} $null 'plc'

# tia_portal_db_api_probe: probe DB200 member composition import methods by direct navigation.
Register-Tool 'tia_portal_db_api_probe' 'Read-only: report the Openness API of a DB interface and its members composition.' @{
    type = 'object'
    properties = @{ blockName = @{ type = 'string' } }
    required = @('blockName')
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $null
    $db = $null
    foreach ($g in @($plcs[0].BlockGroup.BlockGroups)) {
        if ($g.Name -eq 'DB') { foreach ($b in @($g.Blocks)) { if ($b.Name -eq [string]$toolArgs.blockName) { $db = $b; break } } }
        if ($db) { break }
    }
    if (-not $db) { return (New-NativeFail 'validation_error' 'DB not found via direct navigation.') }
    $out = @{ block = $db.Name; interfaceType = $db.Interface.GetType().FullName }
    foreach ($p in $db.Interface.GetType().GetProperties()) {
        if ($p.Name -eq 'Sections') {
            $c = $p.GetValue($db.Interface, $null)
            $out.sectionsType = $c.GetType().FullName
            $out.sectionsMethods = @($c.GetType().GetMethods() | ForEach-Object { $_.Name } | Where-Object { $_ -match 'Import|Create|Add' } | Sort-Object -Unique)
        }
    }
    $none = @($db.Interface.Sections | Where-Object { $_.Name -eq 'None' }) | Select-Object -First 1
    if ($none) {
        $out.noneType = $none.GetType().FullName
        $out.noneMethods = @($none.GetType().GetMethods() | ForEach-Object { $_.Name } | Where-Object { $_ -match 'Import|Create|Add' } | Sort-Object -Unique)
        if ($none.Members) {
            $out.membersType = $none.Members.GetType().FullName
            $out.membersMethods = @($none.Members.GetType().GetMethods() | ForEach-Object { $_.Name } | Where-Object { $_ -match 'Import|Create|Add' } | Sort-Object -Unique)
        }
    }
    return (New-NativeOk $out)
} $null 'plc'

# tia_portal_plc_creation_probe: inspect Openness creation methods for PLC types.
Register-Tool 'tia_portal_plc_creation_probe' 'Read-only: list Create methods on the PLC Type composition.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $null
    $tg = $plcs[0].TypeGroup
    $out = @{ typeGroupType = $tg.GetType().FullName }
    foreach ($p in $tg.GetType().GetProperties()) {
        if ($p.Name -eq 'Types') {
            $c = $p.GetValue($tg, $null)
            $out.compositionType = $c.GetType().FullName
            $out.methods = @($c.GetType().GetMethods() | ForEach-Object { $_.Name } | Sort-Object -Unique)
            $out.properties = @($c.GetType().GetProperties() | ForEach-Object { $_.Name } | Sort-Object -Unique)
        }
    }
    return (New-NativeOk $out)
} $null 'plc'

# tia_portal_db_members: list top-level members of a DB with their data types.
Register-Tool 'tia_portal_db_members' 'Read-only: list top-level interface members of a PLC data block (name, data type, array info).' @{
    type = 'object'
    properties = @{
        blockName = @{ type = 'string' }
        plcName = @{ type = 'string' }
        nameFilter = @{ type = 'string'; description = 'Optional substring filter on member names.' }
    }
    required = @('blockName')
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'environment' 'No matching PLC found.') }
    $db = $null
    $stack = New-Object System.Collections.Stack
    $stack.Push($plcs[0].BlockGroup)
    while ($stack.Count -gt 0) {
        $group = $stack.Pop()
        foreach ($b in @($group.Blocks)) { if ($b.Name -eq [string]$toolArgs.blockName) { $db = $b; break } }
        if ($db) { break }
        foreach ($g in @($group.BlockGroups)) { $stack.Push($g) }
    }
    if (-not $db) { return (New-NativeFail 'validation_error' "DB '$($toolArgs.blockName)' not found.") }
    $out = @()
    $filter = [string]$toolArgs.nameFilter
    foreach ($sec in @($db.Interface.Sections)) {
        foreach ($m in @($sec.Members)) {
            $nm = [string]$m.Name
            if ($filter -and $nm -notlike ('*' + $filter + '*')) { continue }
            $out += @{ section = [string]$sec.Name; name = $nm; dataType = [string]$m.DataType;
                       arrayInfo = [string]$m.ArrayInfo }
        }
    }
    return (New-NativeOk @{ block = [string]$db.Name; memberCount = $out.Count; members = $out })
} $null 'plc'

# tia_portal_db_member_probe: read Openness attributes of a DB member (e.g. HMI access flags)
Register-Tool 'tia_portal_db_member_probe' 'Read all Openness attributes of a DB member. blockName + memberPath with slash-separated names (e.g. Recipes/Materials/Material).' @{
    type = 'object'
    properties = @{
        blockName = @{ type = 'string' }
        memberPath = @{ type = 'string' }
        plcName = @{ type = 'string' }
    }
    required = @('blockName', 'memberPath')
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found.') }
    $db = $null
    $stack = New-Object System.Collections.Stack
    $stack.Push($plcs[0].BlockGroup)
    while ($stack.Count -gt 0) {
        $group = $stack.Pop()
        foreach ($b in @($group.Blocks)) { if ($b.Name -eq $toolArgs.blockName) { $db = $b; break } }
        if ($db) { break }
        foreach ($g in @($group.BlockGroups)) { $stack.Push($g) }
    }
    if (-not $db) { return (New-NativeFail 'validation_error' "DB '$($toolArgs.blockName)' not found.") }
    $segments = @([string]$toolArgs.memberPath -split '/')
    $current = $db.Interface
    foreach ($seg in $segments) {
        $next = $null
        foreach ($propName in @('Members', 'Sections')) {
            $pi = $current.GetType().GetProperty($propName)
            if ($null -eq $pi) { continue }
            $coll = $pi.GetValue($current, $null)
            foreach ($item in @($coll)) {
                if ($item.Name -eq $seg) { $next = $item; break }
            }
            if ($null -ne $next) { break }
        }
        if ($null -eq $next) { return (New-NativeFail 'validation_error' "member segment '$seg' not found.") }
        $current = $next
    }
    $attrs = @{}
    foreach ($ai in $current.GetAttributeInfos()) {
        $n = [string]$ai.Name
        $v = $current.GetAttribute($n)
        $attrs[$n] = if ($null -eq $v) { $null } else { [string]$v }
    }
    return (New-NativeOk @{ block = [string]$db.Name; member = [string]$toolArgs.memberPath; type = $current.GetType().FullName; attributes = $attrs })
} $null 'plc'

# tia_portal_watch_table_write: table-level watch table operations
Register-Tool 'tia_portal_watch_table_write' 'Create, delete, export or import PLC watch tables. V21 Openness no longer exposes programmatic watch-entry creation; use export/import XML round-trips for entries. WARNING: create/delete can block for many minutes in attached-GUI mode even though the change commits; the session may wedge and need a restart - prefer dryRun previews, bound your timeouts, and verify the result by listing in a fresh session.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('create', 'delete', 'export', 'import'); description = 'Table-level operation.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to the first PLC).' }
        tableName = @{ type = 'string'; description = 'Watch table name (create/delete/export).' }
        filePath = @{ type = 'string'; description = 'XML file path inside the workspace root (export/import).' }
        confirm = @{ type = 'boolean'; description = 'Required for delete.' }
        dryRun = @{ type = 'boolean'; description = 'Describe what would happen without changing anything.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $op = [string]$toolArgs.operation
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $plc = $plcs[0]
    $tables = $plc.WatchAndForceTableGroup.WatchTables
    switch ($op) {
        'create' {
            if (-not $toolArgs.tableName) { return (New-NativeFail 'validation_error' 'tableName is required for create.') }
            $exists = @($tables | Where-Object { $_.Name -eq $toolArgs.tableName }) | Select-Object -First 1
            if ($exists) { return (New-NativeFail 'validation_error' "watch table '$($toolArgs.tableName)' already exists.") }
            if ($toolArgs.dryRun) { return (New-NativeOk @{ operation = 'create'; plc = [string]$plc.Name; table = [string]$toolArgs.tableName; dryRun = $true; wouldCreate = $true; changed = $false }) }
            $t = $tables.Create([string]$toolArgs.tableName)
            return (New-NativeOk @{ operation = 'create'; plc = [string]$plc.Name; table = [string]$t.Name; saved = $false; note = 'Held in memory. Call save_project to persist.' })
        }
        'delete' {
            if (-not $toolArgs.tableName) { return (New-NativeFail 'validation_error' 'tableName is required for delete.') }
            $t = @($tables | Where-Object { $_.Name -eq $toolArgs.tableName }) | Select-Object -First 1
            if (-not $t) { return (New-NativeFail 'validation_error' "watch table '$($toolArgs.tableName)' not found.") }
            if ($toolArgs.dryRun) {
                return (New-NativeOk @{ operation = 'delete'; plc = [string]$plc.Name; table = [string]$toolArgs.tableName; dryRun = $true; wouldDelete = $true; changed = $false })
            }
            if (-not $toolArgs.confirm) { return (New-NativeFail 'confirmation_required' "watch_table_write delete of '$($toolArgs.tableName)' requires confirm=true.") }
            $t.Delete()
            return (New-NativeOk @{ operation = 'delete'; plc = [string]$plc.Name; table = [string]$toolArgs.tableName; saved = $false; note = 'Held in memory. Call save_project to persist.' })
        }
        'export' {
            if (-not $toolArgs.tableName -or -not $toolArgs.filePath) { return (New-NativeFail 'validation_error' 'tableName and filePath are required for export.') }
            $t = @($tables | Where-Object { $_.Name -eq $toolArgs.tableName }) | Select-Object -First 1
            if (-not $t) { return (New-NativeFail 'validation_error' "watch table '$($toolArgs.tableName)' not found.") }
            $full = Assert-UnderRoot $toolArgs.filePath 'filePath'
            if ($toolArgs.dryRun) { return (New-NativeOk @{ operation = 'export'; table = [string]$t.Name; file = $full; dryRun = $true; wouldExport = $true; changed = $false }) }
            $parent = Split-Path $full -Parent
            if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent | Out-Null }
            $file = New-Object System.IO.FileInfo($full)
            if ($file.Exists) { $file.Delete() }
            $t.Export($file, [Siemens.Engineering.ExportOptions]::WithDefaults)
            return (New-NativeOk @{ operation = 'export'; table = [string]$t.Name; file = $full; sizeBytes = $file.Length })
        }
        'import' {
            if (-not $toolArgs.filePath) { return (New-NativeFail 'validation_error' 'filePath is required for import.') }
            $full = Assert-UnderRoot $toolArgs.filePath 'filePath'
            if (-not (Test-Path $full)) { return (New-NativeFail 'validation_error' "file '$full' does not exist.") }
            if ($toolArgs.dryRun) { return (New-NativeOk @{ operation = 'import'; plc = [string]$plc.Name; file = $full; dryRun = $true; wouldImport = $true; changed = $false }) }
            $tables.Import((New-Object System.IO.FileInfo($full)), [Siemens.Engineering.ImportOptions]::Override)
            return (New-NativeOk @{ operation = 'import'; plc = [string]$plc.Name; file = $full; saved = $false; note = 'Held in memory. Call save_project to persist.' })
        }
        default { return (New-NativeFail 'validation_error' "operation '$op' is not supported (create, delete, export, import).") }
    }
} $null 'project'

# tia_portal_plc_instance_db_create: create an instance DB of an FB via Openness.
Register-Tool 'tia_portal_plc_instance_db_create' 'Create an instance DB for an existing FB in the bound PLC (Openness CreateInstanceDB). dryRun previews without mutation; name must be unique.' @{
    type = 'object'
    properties = @{
        name = @{ type = 'string'; description = 'Name of the instance DB to create.' }
        instanceOfName = @{ type = 'string'; description = 'Name of the FB this DB is an instance of.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to first PLC).' }
        number = @{ type = 'integer'; description = 'Optional block number; 0 = auto-numbered.' }
        dryRun = @{ type = 'boolean'; description = 'Preview without creating.' }
    }
    required = @('name', 'instanceOfName')
} {
    param($envCtx, $toolArgs)
    $name = [string]$toolArgs.name
    $inst = [string]$toolArgs.instanceOfName
    if ([string]::IsNullOrWhiteSpace($name) -or [string]::IsNullOrWhiteSpace($inst)) {
        return (New-NativeFail 'validation_error' 'name and instanceOfName are required.')
    }
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $blocks = $plcs[0].BlockGroup.Blocks
    $existing = @($blocks | Where-Object { $_.Name -eq $name })
    if ($existing.Count -gt 0) { return (New-NativeFail 'validation_error' "block '$name' already exists.") }
    if (-not @($blocks | Where-Object { $_.Name -eq $inst }).Count) {
        return (New-NativeFail 'validation_error' "FB '$inst' not found in the bound PLC.")
    }
    if ($toolArgs.dryRun) {
        return (New-NativeOk @{ name = $name; instanceOf = $inst; dryRun = $true; wouldCreate = $true; changed = $false })
    }
    $method = $null
    try { $method = $blocks.GetType().GetMethod('CreateInstanceDB') } catch { }
    if (-not $method) { return (New-NativeFail 'environment' 'Openness CreateInstanceDB method not available.') }
    try {
        $num = if ($null -ne $toolArgs.number) { [int]$toolArgs.number } else { 0 }
        [void]$method.Invoke($blocks, @($name, ($num -eq 0), $num, $inst))
    } catch {
        return (New-NativeFail 'engineering_rejected' $_.Exception.Message)
    }
    return (New-NativeOk @{ name = $name; instanceOf = $inst; saved = $false; note = 'Held in memory. Call save_project to persist.' })
} $null 'plc'

# tia_portal_plc_block_import_xml: import a full SimaticML XML document into the
# bound PLC, optionally deleting the existing block first (bypasses the
# .s7dcl-only normalization of update_block_logic).
Register-Tool 'tia_portal_plc_block_import_xml' 'Import a full SimaticML XML export (--- FILE: X.xml --- document) into the bound PLC. The wrapper update_block_logic path only forwards the source sections; this tool imports the complete document, which is what mixed SCL/LAD blocks need. dryRun validates only. deleteFirst=true removes the existing block (delete dependent instance DBs first).' @{
    type = 'object'
    properties = @{
        filePath = @{ type = 'string'; description = 'XML path inside the workspace root (must start with --- FILE: <block>.xml ---).' }
        blockName = @{ type = 'string'; description = 'Block name (must match the Name element inside the XML).' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to first PLC).' }
        deleteFirst = @{ type = 'boolean'; description = 'Delete an existing block with that name before importing.' }
        dryRun = @{ type = 'boolean'; description = 'Preview without importing.' }
    }
    required = @('filePath', 'blockName')
} {
    param($envCtx, $toolArgs)
    $full = Assert-UnderRoot $toolArgs.filePath 'filePath'
    if (-not (Test-Path -LiteralPath $full)) { return (New-NativeFail 'validation_error' "file '$full' does not exist.") }
    $name = [string]$toolArgs.blockName
    if ([string]::IsNullOrWhiteSpace($name)) { return (New-NativeFail 'validation_error' 'blockName is required.') }
    $raw = [IO.File]::ReadAllText($full)
    if ($raw -notmatch '--- FILE: .*\.xml ---') { return (New-NativeFail 'validation_error', 'document must contain the --- FILE: <block>.xml --- header') }
    if ($raw -notmatch [regex]::Escape("<Name>$name</Name>")) { return (New-NativeFail 'validation_error', "the document does not declare a block named '$name'") }
    # Siemens' Import() reads the file as raw SimaticML; the MCP '--- FILE:' header
    # and any BOM must be stripped first.
    $clean = $raw -replace '^\uFEFF', '' -replace '(?m)^--- FILE: .*\.xml ---\r?\n', ''
    if ($clean -ne $raw) { [IO.File]::WriteAllText($full, $clean) }
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $blocks = $plcs[0].BlockGroup.Blocks
    $existing = @($blocks | Where-Object { $_.Name -eq $name })
    if ($toolArgs.dryRun) {
        return (New-NativeOk @{ block = $name; file = $full; dryRun = $true; exists = ($existing.Count -gt 0); wouldImport = $true; changed = $false })
    }
    if ($existing.Count -gt 0) {
        if (-not $toolArgs.deleteFirst) {
            return (New-NativeFail 'validation_error' "block '$name' already exists; pass deleteFirst=true to replace it.")
        }
        try { $existing[0].Delete() } catch { return (New-NativeFail 'engineering_rejected' "delete of '$name' failed: $($_.Exception.Message)") }
    }
    try {
        $blocks.Import((New-Object System.IO.FileInfo($full)), [Siemens.Engineering.ImportOptions]::Override)
    } catch {
        return (New-NativeFail 'engineering_rejected' ($_.Exception.Message))
    }
    return (New-NativeOk @{ block = $name; file = $full; saved = $false; note = 'Held in memory. Call save_project to persist.' })
} $null 'plc'

# tia_portal_watch_table_generate: build a SimaticML watch table from s7_config
# variables and import it into the bound PLC (V21 has no programmatic entry API).
Register-Tool 'tia_portal_watch_table_generate' 'Generate a watch table from s7_config variables and import it into the bound PLC. Provide tableName + variables (symbolic names or short names from s7_config.json). dryRun previews without mutation. Held in memory until save_project.' @{
    type = 'object'
    properties = @{
        tableName = @{ type = 'string'; description = 'Name of the watch table to create.' }
        variables = @{ type = 'array'; items = @{ type = 'string' }; description = 'Variables from s7_config.json (full names or short names).' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to first PLC).' }
        outputFile = @{ type = 'string'; description = 'Optional XML path inside the workspace root; default _ref/watch-<table>.xml.' }
        dryRun = @{ type = 'boolean'; description = 'Preview without importing.' }
    }
    required = @('tableName', 'variables')
} {
    param($envCtx, $toolArgs)
    $tableName = [string]$toolArgs.tableName
    if ([string]::IsNullOrWhiteSpace($tableName)) { return (New-NativeFail 'validation_error' 'tableName is required.') }
    $vars = @($toolArgs.variables | Where-Object { $_ })
    if ($vars.Count -eq 0) { return (New-NativeFail 'validation_error' 'variables must contain at least one name.') }
    $pyCmd = Get-Command 'python.exe' -ErrorAction SilentlyContinue
    if (-not $pyCmd) { return (New-NativeFail 'environment' 'python.exe not found on PATH.') }
    $helper = Join-Path $PSScriptRoot 'tools\s7\generate_watch_table.py'
    if (-not (Test-Path -LiteralPath $helper)) { return (New-NativeFail 'environment' "watch-table helper not found: $helper") }
    $outPath = if ($toolArgs.outputFile) { [string]$toolArgs.outputFile } else { Join-Path $script:workspaceRoot ("_ref\watch-" + ($tableName -replace '[^\w.-]', '_') + ".xml") }
    $full = Assert-UnderRoot $outPath 'outputFile'
    $parent = Split-Path $full -Parent
    if (-not (Test-Path $parent)) { New-Item -ItemType Directory -Path $parent -Force | Out-Null }
    $cli = @('"' + ($helper -replace '"','\"') + '"', '--table-name', '"' + ($tableName -replace '"','\"') + '"',
             '--output', '"' + ($full -replace '"','\"') + '"')
    foreach ($v in $vars) { $cli += '"' + ([string]$v -replace '"','\"') + '"' }
    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = $pyCmd.Source
    $psi.Arguments = $cli -join ' '
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    try { [void]$proc.Start() } catch { return (New-NativeFail 'environment' "cannot start generator: $($_.Exception.Message)") }
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) { return (New-NativeFail 'validation_error' (($stderr -replace '\r?\n', ' ').Trim())) }
    if (-not (Test-Path -LiteralPath $full)) { return (New-NativeFail 'environment' "generator produced no XML at $full") }
    if ($toolArgs.dryRun) {
        return (New-NativeOk @{ table = $tableName; file = $full; variables = $vars; dryRun = $true; wouldImport = $true; changed = $false })
    }
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $tables = $plcs[0].WatchAndForceTableGroup.WatchTables
    try { $tables.Import((New-Object System.IO.FileInfo($full)), [Siemens.Engineering.ImportOptions]::Override) }
    catch { return (New-NativeFail 'engineering_rejected' $_.Exception.Message) }
    return (New-NativeOk @{ table = $tableName; file = $full; variables = $vars; saved = $false; note = 'Held in memory. Call save_project to persist.' })
} $null 'project'

# tia_portal_cax_import: import a CAx file into the project
Register-Tool 'tia_portal_cax_import' 'Import a CAx (AML) file into the bound project. option: MoveToParkingLot (default), OverwriteTiaDevice, RetainTiaDevice.' @{
    type = 'object'
    properties = @{
        srcFile = @{ type = 'string'; description = 'CAx file path inside the workspace root.' }
        option = @{ type = 'string'; enum = @('MoveToParkingLot', 'OverwriteTiaDevice', 'RetainTiaDevice') }
        dryRun = @{ type = 'boolean'; description = 'Validate the file and report what would be imported without importing.' }
    }
    required = @('srcFile')
} {
    param($envCtx, $toolArgs)
    $full = Assert-UnderRoot $toolArgs.srcFile 'srcFile'
    if (-not (Test-Path $full)) { return (New-NativeFail 'validation_error' "file '$full' does not exist.") }
    $optName = 'MoveToParkingLot'
    if ($toolArgs.option) { $optName = [string]$toolArgs.option }
    $opt = [Enum]::Parse([Siemens.Engineering.Cax.CaxImportOptions], $optName, $true)
    $cax = Invoke-GetService $envCtx.project ([Siemens.Engineering.Cax.CaxProvider])
    if (-not $cax) { return (New-NativeFail 'environment' 'CaxProvider service is not available on this project.') }
    if ($toolArgs.dryRun) {
        $size = (Get-Item -LiteralPath $full).Length
        return (New-NativeOk @{ dryRun = $true; wouldImport = $full; sizeBytes = $size; option = $optName; changed = $false })
    }
    [void]$cax.Import((New-Object System.IO.FileInfo($full)), $opt)
    return (New-NativeOk @{ imported = $full; option = $optName; saved = $false; note = 'Held in memory. Call save_project to persist.' })
} $null 'project'

# tia_portal_retrieve_from_archive: retrieve a project archive
Register-Tool 'tia_portal_retrieve_from_archive' 'Retrieve a project archive (.zap/.ap*) into a folder inside the workspace root and open it. The retrieved project must be allowlisted or it is closed again.' @{
    type = 'object'
    properties = @{
        archiveFile = @{ type = 'string'; description = 'Archive file path inside the workspace root.' }
        targetFolder = @{ type = 'string'; description = 'Target folder inside the workspace root.' }
        dryRun = @{ type = 'boolean'; description = 'Validate the archive and target folder without retrieving or opening anything.' }
    }
    required = @('archiveFile', 'targetFolder')
} {
    param($envCtx, $toolArgs)
    $src = Assert-UnderRoot $toolArgs.archiveFile 'archiveFile'
    $dst = Assert-UnderRoot $toolArgs.targetFolder 'targetFolder'
    if (-not (Test-Path $src)) { return (New-NativeFail 'validation_error' "archive '$src' does not exist.") }
    if ($toolArgs.dryRun) {
        $size = (Get-Item -LiteralPath $src).Length
        return (New-NativeOk @{ dryRun = $true; wouldRetrieve = $src; sizeBytes = $size; targetFolder = $dst; targetExists = (Test-Path $dst); changed = $false })
    }
    if (-not (Test-Path $dst)) { New-Item -ItemType Directory -Path $dst | Out-Null }
    $proj = $envCtx.tia.Projects.Retrieve((New-Object System.IO.FileInfo($src)), (New-Object System.IO.DirectoryInfo($dst)))
    $path = $proj.Path.FullName
    if (-not (Test-AllowedProject $path)) {
        try { $proj.Close() } catch { }
        return (New-NativeFail 'access_denied' "retrieved project '$path' is not in the allowed-projects list; it was closed again.")
    }
    return (New-NativeOk @{ project = [string]$proj.Name; path = $path; targetFolder = $dst })
} $null 'project'

# tia_portal_block_source_bulk: bulk read of PLC external sources (block sources)
Register-Tool 'tia_portal_block_source_bulk' 'Bulk-read all PLC external sources (block sources) from the bound project.' @{
    type = 'object'
    properties = @{
        plcName = @{ type = 'string'; description = 'Optional PLC name; omit to read every PLC.' }
    }
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $toolArgs.plcName
    if ($plcs.Count -eq 0) { return (New-NativeFail 'validation_error' 'No matching PLC found in the bound project.') }
    $out = @()
    foreach ($plc in $plcs) {
        $srcs = @()
        $warn = ''
        try {
            $grp = $plc.ExternalSourceGroup
            $list = @($grp.ExternalSources)
            foreach ($s in $list) { $srcs += (Get-AttributeMap $s) }
        } catch { $warn = $_.Exception.Message }
        $out += @{ plc = [string]$plc.Name; externalSources = $srcs; warning = $warn }
    }
    return (New-NativeOk @{ plcs = $out })
} $null 'project'

# ---- PLCSIM Advanced UIA helpers ----
# Only load the framework UI Automation assemblies. Do not compile C# or use P/Invoke
# here: endpoint protection flags dynamically compiled native code as suspicious.
# With -DisablePlcSim the tool fails before touching UIA, so the assemblies are not
# loaded at all and the server process stays free of UI Automation by default.
if (-not $DisablePlcSim) {
    Add-Type -AssemblyName UIAutomationClient, UIAutomationTypes -ErrorAction SilentlyContinue
}

$script:PlcSimProc = $null
function Get-PlcSimTree {
    if ($null -eq $script:PlcSimProc -or $script:PlcSimProc.HasExited) {
        $script:PlcSimProc = Get-Process -Name 'Siemens.Simatic.PlcSim.Advanced.UserInterface' -ErrorAction SilentlyContinue | Select-Object -First 1
    }
    if (-not $script:PlcSimProc) { return @{ ok = $false; msg = 'PLCSIM UI process not running' } }
    # $pid is a read-only PowerShell automatic variable - never assign to it.
    $procId = $script:PlcSimProc.Id
    $root = [Windows.Automation.AutomationElement]::RootElement
    $cond = New-Object Windows.Automation.PropertyCondition([Windows.Automation.AutomationElement]::ProcessIdProperty, $procId)
    $all = @($root.FindAll([Windows.Automation.TreeScope]::Descendants, $cond))
    return @{ ok = $true; all = $all; root = $root; cond = $cond; pid = $procId }
}
function PlcSim-FindEl([array]$all, [string]$id) { @($all | Where-Object { [string]$_.Current.AutomationId -eq $id }) | Select-Object -First 1 }
function PlcSim-State([array]$all, [string]$id) {
    $e = PlcSim-FindEl $all $id
    if (-not $e) { return "NOTFOUND" }
    $c = $e.Current
    return ("{0}: en={1} vis={2}" -f $id, $c.IsEnabled, $c.IsVisible)
}
function PlcSim-Click([array]$all, [string]$id) {
    $e = PlcSim-FindEl $all $id
    if (-not $e) { return $false }
    # Prefer UIA patterns over synthetic mouse input: no P/Invoke, no focus stealing,
    # and it works when the window is not foregrounded. Try the common control patterns.
    foreach ($pat in @([System.Windows.Automation.InvokePattern]::Pattern,
                       [System.Windows.Automation.SelectionItemPattern]::Pattern,
                       [System.Windows.Automation.TogglePattern]::Pattern)) {
        try {
            $p = $e.GetCurrentPattern($pat)
            if ($null -ne $p) {
                if ($p -is [System.Windows.Automation.InvokePattern]) { $p.Invoke() }
                elseif ($p -is [System.Windows.Automation.SelectionItemPattern]) { $p.Select() }
                else { $p.Toggle() }
                return $true
            }
        } catch { }
    }
    try {
        $leg = $e.GetCurrentPattern([System.Windows.Automation.LegacyIAccessiblePattern]::Pattern)
        if ($leg) { $leg.Current.DoDefaultAction(); return $true }
    } catch { }
    return $false
}
function PlcSim-SetVal([array]$all, [string]$id, [string]$v) {
    $e = PlcSim-FindEl $all $id
    if (-not $e) { return $false }
    $vp = $e.GetCurrentPattern([Windows.Automation.ValuePattern]::Pattern)
    $vp.SetValue($v)
    return $true
}
function PlcSim-InstanceName {
    $t = Get-PlcSimTree
    if (-not $t.ok) { return $t.msg }
    $want = $env:TIA_PLCSIM_INSTANCE
    if ([string]::IsNullOrWhiteSpace($want)) { $want = '*_Sim' }
    $el = @($t.all | Where-Object { [string]$_.Current.Name -like $want }) | Select-Object -First 1
    if (-not $el) { return 'instance_row_not_found' }
    return 'instance_row_found'
}

# tia_portal_plc_sim: PLCSIM integration control for the bound project.
# operations: compile (delegates to upstream compile_check), status, start_instance,
# fill_instance, confirm_instance, power_on, power_off, run_cpu, stop_cpu, online_access_on, online_access_off.
Register-Tool 'tia_portal_plc_sim' 'PLCSIM Advanced integration control for the bound project. operation=compile delegates to upstream tia-mcp compile_check. operation=status reads PLCSIM UI control states. start_instance opens the instance creation panel; fill_instance sets name/IP/mask/gateway (params: name, ip, mask, gateway); confirm_instance clicks the panel Start button to create the instance. power_on/power_off toggles the instance power. run_cpu/stop_cpu sets the CPU run state. online_access_on/online_access_off enables/disables the PLCSIM virtual Ethernet adapter for TIA online access.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('compile','status','start_instance','fill_instance','confirm_instance','power_on','power_off','run_cpu','stop_cpu','online_access_on','online_access_off'); description = 'PLCSIM operation.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name; omit to use first PLC.' }
        name = @{ type = 'string'; description = 'Instance name (fill_instance).' }
        ip = @{ type = 'string'; description = 'Instance IP address [X1] (fill_instance).' }
        mask = @{ type = 'string'; description = 'Subnet mask (fill_instance).' }
        gateway = @{ type = 'string'; description = 'Default gateway (fill_instance).' }
    }
} {
    param($envCtx, $toolArgs)
    if ($DisablePlcSim) {
        return (New-NativeFail 'disabled', 'tia_portal_plc_sim is disabled on this machine (-DisablePlcSim): its UI Automation window scan is blocked by endpoint protection. Use the PLCSIM Advanced GUI directly.')
    }
    $operation = 'compile'
    if ($toolArgs.operation) { $operation = [string]$toolArgs.operation }
    $warnings = @()

    if ($operation -eq 'compile') {
        $args = @{}
        if ($toolArgs.plcName) { $args['plcName'] = [string]$toolArgs.plcName }
        $r = Invoke-UpstreamTool 'compile_check' $args
        if (-not $r.success) { return (New-NativeFail 'runtime', "PLCSIM compile (via upstream compile_check) failed: $($r.error)") }
        $cr = $r.result
        $overall = 'unknown'
        try {
            $ct = @($cr.content) | Where-Object { $_.type -eq 'text' } | Select-Object -First 1
            if ($ct) { $doc = $ct.text | ConvertFrom-Json; if ($doc.result.value.overallState) { $overall = [string]$doc.result.value.overallState } }
        } catch { }
        $out = @{ operation = 'compile'; compiled = $true; delegatedTo = 'compile_check'; overallState = $overall }
        $out['plcsim'] = @{ requiredInstance = 'PLCSIM Advanced instance for this project; CPU reachable at its configured IP (virtual Ethernet adapter mode - Softbus is not reachable by an S7 TCP client)' }
        return (New-NativeOk @{ operation = 'compile'; compiled = $true; delegatedTo = 'compile_check'; overallState = $overall } $warnings)
    }

    $t = Get-PlcSimTree
    if (-not $t.ok) { return (New-NativeFail 'not_running', $t.msg) }
    $all = $t.all

    switch ($operation) {
        'status' {
            $st = @{}
            foreach ($id in @('UIAutPLCSIMAdv_StartInstance','UIAutPLCSIMAdv_InstanceInfoStartButton','UIAutPLCSIMAdv_RunningInstancesPowerOnOffButton','UIAutPLCSIMAdv_PlcStateRunButton','UIAutPLCSIMAdv_PlcStateStopButton','UIAutPLCSIMAdv_OnlineAccessSwitch','UIAutPLCSIMAdv_ActiveInstances','UIAutPLCSIMAdv_RunningInstancesList')) {
                $st[$id] = PlcSim-State $all $id
            }
            $inst = PlcSim-InstanceName
            return (New-NativeOk @{ operation = 'status'; controls = $st; instance = $inst })
        }
        'start_instance' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_StartInstance'
            if (-not $ok) { return (New-NativeFail 'not_found', 'StartInstance control not found') }
            Start-Sleep -Seconds 3
            return (New-NativeOk @{ operation = 'start_instance'; started = $true; note = 'Instance creation panel opened' })
        }
        'fill_instance' {
            $name = [string]$toolArgs.name
            $ip = [string]$toolArgs.ip
            $mask = [string]$toolArgs.mask
            $gw = [string]$toolArgs.gateway
            $set = @{}
            if ($name) { $set['UIAutPLCSIMAdv_InstanceInfoName'] = $name }
            if ($ip) { $set['UIAutPLCSIMAdv_InstanceInfoIPAddress'] = $ip }
            if ($mask) { $set['UIAutPLCSIMAdv_InstanceInfoSubnetMask'] = $mask }
            if ($gw) { $set['UIAutPLCSIMAdv_InstanceInfoDefaultGateway'] = $gw }
            $results = @{}
            foreach ($id in $set.Keys) {
                $ok = PlcSim-SetVal $all $id $set[$id]
                $results[$id] = @{ value = $set[$id]; ok = $ok }
            }
            return (New-NativeOk @{ operation = 'fill_instance'; fields = $results })
        }
        'confirm_instance' {
            # Clicks the Start button in the instance-creation panel opened by start_instance.
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_InstanceInfoStartButton'
            if (-not $ok) {
                return (New-NativeFail 'not_found', 'InstanceInfoStartButton not found or not invokable. Run operation=start_instance first, then check operation=status.')
            }
            Start-Sleep -Seconds 5
            return (New-NativeOk @{ operation = 'confirm_instance'; submitted = $true; note = 'Instance creation submitted. Use operation=status to verify the instance row.' })
        }
        'power_on' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_RunningInstancesPowerOnOffButton'
            if (-not $ok) { return (New-NativeFail 'not_found', 'PowerOnOff control not found') }
            Start-Sleep -Seconds 5
            return (New-NativeOk @{ operation = 'power_on'; powered = $true })
        }
        'power_off' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_RunningInstancesPowerOnOffButton'
            if (-not $ok) { return (New-NativeFail 'not_found', 'PowerOnOff control not found') }
            Start-Sleep -Seconds 5
            return (New-NativeOk @{ operation = 'power_off'; powered = $false })
        }
        'run_cpu' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_PlcStateRunButton'
            if (-not $ok) { return (New-NativeFail 'not_found', 'Run control not found') }
            Start-Sleep -Seconds 5
            return (New-NativeOk @{ operation = 'run_cpu'; running = $true })
        }
        'stop_cpu' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_PlcStateStopButton'
            if (-not $ok) { return (New-NativeFail 'not_found', 'Stop control not found') }
            Start-Sleep -Seconds 5
            return (New-NativeOk @{ operation = 'stop_cpu'; running = $false })
        }
        'online_access_on' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_OnlineAccessGfxToggle'
            if (-not $ok) { return (New-NativeFail 'not_found', 'OnlineAccess toggle not found') }
            Start-Sleep -Seconds 3
            return (New-NativeOk @{ operation = 'online_access_on'; online = $true })
        }
        'online_access_off' {
            $ok = PlcSim-Click $all 'UIAutPLCSIMAdv_OnlineAccessGfxToggle'
            if (-not $ok) { return (New-NativeFail 'not_found', 'OnlineAccess toggle not found') }
            Start-Sleep -Seconds 3
            return (New-NativeOk @{ operation = 'online_access_off'; online = $false })
        }
        default {
            return (New-NativeFail 'validation_error', "Unsupported PLCSIM operation: $operation")
        }
    }
} $null 'hmi'

# tia_portal_screen_create: create an additional Unified HMI screen
Register-Tool 'tia_portal_screen_create' 'Create a new WinCC Unified screen in the bound HMI. Params: name (required), width, height. Refuses to overwrite an existing screen.' @{
    type = 'object'
    properties = @{
        name = @{ type = 'string'; description = 'Name of the new screen.' }
        width = @{ type = 'integer'; description = 'Screen width in pixels (default 1024).' }
        height = @{ type = 'integer'; description = 'Screen height in pixels (default 600).' }
    }
    required = @('name')
} {
    param($envCtx, $toolArgs)
    $name = [string]$toolArgs.name
    if ([string]::IsNullOrWhiteSpace($name)) { return (New-NativeFail 'validation_error' 'name is required.') }
    $hmi = $envCtx.hmi
    $existing = @($hmi.Screens | Where-Object { $_.Name -eq $name })
    if ($existing.Count -gt 0) { return (New-NativeFail 'validation_error' "screen '$name' already exists.") }
    $w = 1024; $hgt = 600
    if ($toolArgs.width) { $w = [int]$toolArgs.width }
    if ($toolArgs.height) { $hgt = [int]$toolArgs.height }
    try {
        $screen = $hmi.Screens.Create($name)
        $screen.Width = $w; $screen.Height = $hgt
        $screen.BackColor = (C 244 246 250)
        return (New-NativeOk @{ screen = $screen.Name; width = [int]$screen.Width; height = [int]$screen.Height })
    } catch {
        return (New-NativeFail 'runtime' "Could not create screen '$name': $($_.Exception.Message)")
    }
} $null 'hmi'

# ---- helpers for the generated demo screens ----
function New-HmiText($screen, [string]$name, [string]$text, [int]$l, [int]$t, [int]$w, [int]$h, $color, [int]$size, [bool]$bold) {
    $it = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiText]) $name
    $it.Left = $l; $it.Top = $t; $it.Width = $w; $it.Height = $h
    Set-HmiText $it.Text $text
    $it.ForeColor = $color
    $it.Font.Size = $size
    if ($bold) { $it.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold }
    return $it
}
function New-HmiRect($screen, [string]$name, [int]$l, [int]$t, [int]$w, [int]$h, $back, $border, [int]$bw) {
    $it = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiRectangle]) $name
    $it.Left = $l; $it.Top = $t; $it.Width = $w; $it.Height = $h
    $it.BackColor = $back
    if ($null -ne $border) { $it.BorderColor = $border }
    $it.BorderWidth = $bw
    return $it
}
function New-HmiCircle($screen, [string]$name, [int]$cx, [int]$cy, [int]$r, $back, [int]$bw) {
    $it = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Shapes.HmiCircle]) $name
    $it.CenterX = $cx; $it.CenterY = $cy; $it.Radius = $r
    $it.BackColor = $back; $it.BorderWidth = $bw
    return $it
}
function New-HmiButton($screen, [string]$name, [string]$text, [int]$l, [int]$t, [int]$w, [int]$h, $back, $fore, [int]$size) {
    $it = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Widgets.HmiButton]) $name
    $it.Left = $l; $it.Top = $t; $it.Width = $w; $it.Height = $h
    Set-HmiText $it.Text $text
    $it.BackColor = $back; $it.ForeColor = $fore
    $it.Font.Size = $size
    $it.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold
    return $it
}
function New-HmiIo($screen, [string]$name, [int]$l, [int]$t, [int]$w, [int]$h, [string]$tag, [int]$size, $fore, $back) {
    $it = Get-OrCreateItem $screen ([Siemens.Engineering.HmiUnified.UI.Widgets.HmiIOField]) $name
    $it.Left = $l; $it.Top = $t; $it.Width = $w; $it.Height = $h
    if ($tag) { $it.ProcessValue = $tag }
    $it.ForeColor = $fore
    $it.Font.Size = $size
    $it.Font.Weight = [Siemens.Engineering.HmiUnified.UI.Enum.HmiFontWeight]::Bold
    if ($null -ne $back) { try { $it.BackColor = $back } catch { } }
    return $it
}
function Add-HmiVisibleDyn($item, [string]$tag) {
    $comp = ([Siemens.Engineering.IEngineeringObject]$item).GetComposition('Dynamizations')
    if ($null -eq $comp) { throw "no Dynamizations composition on '$($item.Name)'" }
    $m = $comp.GetType().GetMethods() | Where-Object { $_.Name -eq 'Create' -and $_.IsGenericMethodDefinition } | Select-Object -First 1
    if ($null -eq $m) { throw "no generic Create on Dynamizations of '$($item.Name)'" }
    $d = $m.MakeGenericMethod([Siemens.Engineering.HmiUnified.UI.Dynamization.TagDynamization]).Invoke($comp, @('Visible'))
    if ($null -eq $d) { throw "Dynamization creation returned null on '$($item.Name)'" }
    $d.Tag = $tag
}

# tia_portal_build_demo_screens: build MainMenu / AdvancedInputs / Safety with the MotorOverview palette
Register-Tool 'tia_portal_build_demo_screens' 'Build one of the generated Unified screens (MainMenu, AdvancedInputs, Safety) with the MotorOverview palette: header, cards, live IO fields bound to MotorTags, indicator lamps with tag dynamizations and navigation buttons.' @{
    type = 'object'
    properties = @{
        screen = @{ type = 'string'; enum = @('MainMenu', 'AdvancedInputs', 'Safety'); description = 'Which screen to build.' }
    }
    required = @('screen')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $name = [string]$toolArgs.screen
    $screen = @($hmi.Screens | Where-Object { $_.Name -eq $name }) | Select-Object -First 1
    if (-not $screen) { return (New-NativeFail 'validation_error' "screen '$name' not found; create it first.") }

    $dark   = C 15 43 70
    $accent = C 0 166 237
    $green  = C 22 163 74
    $red    = C 220 38 38
    $amber  = C 245 158 11
    $card   = C 255 255 255
    $muted  = C 100 116 139
    $ink    = C 15 23 42
    $line   = C 226 232 240
    $white  = C 255 255 255
    $soft   = C 241 245 249
    $notes  = @()

    $screen.BackColor = (C 244 246 250)
    $screen.Width = 1024; $screen.Height = 600

    switch ($name) {
        'MainMenu' {
            $null = New-HmiRect $screen 'Header' 0 0 1024 84 $dark $null 0
            $null = New-HmiRect $screen 'AccentBar' 0 84 1024 4 $accent $null 0
            $null = New-HmiText $screen 'Title' 'MOTOR DEMO' 40 14 600 40 $white 22 $true
            $null = New-HmiText $screen 'Subtitle' 'Main menu  -  select a screen' 40 52 600 24 (C 148 163 184) 10 $false

            $cards = @(
                @{ key = 'Overview'; x = 40;  n = '01'; cap = 'MOTOR OVERVIEW';  desc = 'Live motor status, speed and start-stop controls.'; btn = 'OPEN OVERVIEW';      btnName = 'NavOverviewButton' },
                @{ key = 'Inputs';   x = 362; n = '02'; cap = 'ADVANCED INPUTS'; desc = 'Validated analog setpoint with range and rate supervision.'; btn = 'OPEN ADVANCED INPUTS'; btnName = 'NavInputsButton' },
                @{ key = 'Safety';   x = 684; n = '03'; cap = 'SAFETY';          desc = 'Latched safe state, motor enable and restart conditions.'; btn = 'OPEN SAFETY';        btnName = 'NavSafetyButton' }
            )
            foreach ($c in $cards) {
                $null = New-HmiRect $screen ("Card" + $c.key) $c.x 140 300 270 $card $line 1
                $null = New-HmiText $screen ("Badge" + $c.key) $c.n ($c.x + 20) 162 40 30 $accent 16 $true
                $null = New-HmiText $screen ("Cap" + $c.key) $c.cap ($c.x + 62) 166 218 26 $ink 12 $true
                $null = New-HmiText $screen ("Desc" + $c.key) $c.desc ($c.x + 20) 210 260 70 $muted 9 $false
                $null = New-HmiButton $screen $c.btnName $c.btn ($c.x + 20) 330 260 56 $accent $white 12
            }

            $null = New-HmiRect $screen 'StatusStrip' 40 440 944 72 $card $line 1
            $null = New-HmiCircle $screen 'StatusStripLamp' 72 476 10 $green 0
            $null = New-HmiText $screen 'StatusStripText' 'SYSTEM READY' 96 462 300 28 $green 12 $true
            $null = New-HmiText $screen 'StatusStripHint' 'Safety standard active  -  advanced input supervised' 400 462 540 28 $muted 9 $false
            $null = New-HmiText $screen 'Footer' 'Main menu  -  Demo  -  generated via Openness' 40 560 700 24 (C 148 163 184) 9 $false
        }

        'AdvancedInputs' {
            $null = New-HmiRect $screen 'Header' 0 0 1024 84 $dark $null 0
            $null = New-HmiRect $screen 'AccentBar' 0 84 1024 4 $accent $null 0
            $null = New-HmiText $screen 'Title' 'ADVANCED INPUTS' 40 14 600 40 $white 22 $true
            $null = New-HmiText $screen 'Subtitle' 'Validated analog setpoint  -  range, rate and fault supervision' 40 52 700 24 (C 148 163 184) 10 $false

            $null = New-HmiRect $screen 'CardSetpoint' 40 120 440 400 $card $line 1
            $null = New-HmiText $screen 'SetpointCaption' 'SETPOINT' 60 136 400 20 $muted 9 $true

            $null = New-HmiText $screen 'RawLabel' 'RAW SETPOINT [rpm]' 60 170 400 20 $ink 10 $false
            $null = New-HmiIo $screen 'RawField' 60 192 400 48 'MotorTags.AdvRawSetpoint' 20 $ink $soft

            $null = New-HmiText $screen 'MinLabel' 'MIN LIMIT [rpm]' 60 252 190 20 $ink 10 $false
            $null = New-HmiIo $screen 'MinField' 60 274 190 44 'MotorTags.AdvMinLimit' 14 $ink $soft
            $null = New-HmiText $screen 'MaxLabel' 'MAX LIMIT [rpm]' 270 252 190 20 $ink 10 $false
            $null = New-HmiIo $screen 'MaxField' 270 274 190 44 'MotorTags.AdvMaxLimit' 14 $ink $soft

            $null = New-HmiText $screen 'RateLabel' 'MAX RATE [rpm/cycle]' 60 330 400 20 $ink 10 $false
            $null = New-HmiIo $screen 'RateField' 60 352 400 44 'MotorTags.AdvMaxRate' 14 $ink $soft
            $null = New-HmiText $screen 'SetpointHint' 'Values outside the limits or above the rate latch a fault.' 60 410 400 24 $muted 9 $false

            $null = New-HmiRect $screen 'CardValidation' 500 120 484 400 $card $line 1
            $null = New-HmiText $screen 'ValidationCaption' 'VALIDATION' 520 136 440 20 $muted 9 $true
            $null = New-HmiText $screen 'ValidLabel' 'VALID SETPOINT [rpm]' 520 170 240 20 $ink 10 $false
            $null = New-HmiIo $screen 'ValidField' 520 192 440 56 'MotorTags.AdvValidSetpoint' 22 $ink $soft

            $null = New-HmiText $screen 'CodeLabel' 'FAULT CODE' 520 264 160 20 $ink 10 $false
            $null = New-HmiIo $screen 'CodeField' 520 286 140 44 'MotorTags.AdvFaultCode' 14 $ink $soft

            $null = New-HmiCircle $screen 'FaultBase' 706 296 12 (C 203 213 225) 0
            $faultLamp = New-HmiCircle $screen 'FaultLamp' 706 296 12 $red 0
            Add-HmiVisibleDyn $faultLamp 'MotorTags.AdvFault'
            $null = New-HmiText $screen 'FaultText' 'FAULT' 730 284 180 24 $ink 10 $false

            $null = New-HmiCircle $screen 'SafeStopBase' 706 336 12 (C 203 213 225) 0
            $safeLamp = New-HmiCircle $screen 'SafeStopLamp' 706 336 12 $amber 0
            Add-HmiVisibleDyn $safeLamp 'MotorTags.AdvSafeStop'
            $null = New-HmiText $screen 'SafeStopText' 'SAFE STOP' 730 324 180 24 $ink 10 $false

            $null = New-HmiCircle $screen 'ReadyBase' 706 376 12 (C 203 213 225) 0
            $readyLamp = New-HmiCircle $screen 'ReadyLamp' 706 376 12 $green 0
            Add-HmiVisibleDyn $readyLamp 'MotorTags.AdvReady'
            $null = New-HmiText $screen 'ReadyText' 'READY' 730 364 180 24 $ink 10 $false

            $null = New-HmiText $screen 'ValidationHint' 'Enable gates the block, acknowledge clears a latched fault.' 520 420 440 24 $muted 9 $false

            $null = New-HmiButton $screen 'EnableButton' 'ENABLE' 500 450 220 56 $green $white 12
            $null = New-HmiButton $screen 'AckButton' 'ACKNOWLEDGE' 740 450 244 56 $accent $white 12
            $null = New-HmiText $screen 'Footer' 'Advanced input  -  validated setpoint  -  safety supervised' 40 560 700 24 (C 148 163 184) 9 $false
        }

        'Safety' {
            $null = New-HmiRect $screen 'Header' 0 0 1024 84 $dark $null 0
            $null = New-HmiRect $screen 'AccentBar' 0 84 1024 4 $accent $null 0
            $null = New-HmiText $screen 'Title' 'SAFETY STANDARD' 40 14 600 40 $white 22 $true
            $null = New-HmiText $screen 'Subtitle' 'Latched safe state for the advanced input' 40 52 700 24 (C 148 163 184) 10 $false

            $null = New-HmiRect $screen 'CardState' 40 120 460 400 $card $line 1
            $null = New-HmiText $screen 'StateCaption' 'SAFETY STATE' 60 136 420 20 $muted 9 $true

            $null = New-HmiCircle $screen 'SafetyStopBase' 80 196 12 (C 203 213 225) 0
            $s1 = New-HmiCircle $screen 'SafetyStopLamp' 80 196 12 $amber 0
            Add-HmiVisibleDyn $s1 'MotorTags.SafeSafetyStop'
            $null = New-HmiText $screen 'SafetyStopText' 'SAFETY STOP ACTIVE' 106 184 360 26 $ink 11 $true

            $null = New-HmiCircle $screen 'MotorEnableBase' 80 246 12 (C 203 213 225) 0
            $s2 = New-HmiCircle $screen 'MotorEnableLamp' 80 246 12 $green 0
            Add-HmiVisibleDyn $s2 'MotorTags.SafeMotorEnable'
            $null = New-HmiText $screen 'MotorEnableText' 'MOTOR ENABLE' 106 234 360 26 $ink 11 $true

            $null = New-HmiCircle $screen 'StopLatchedBase' 80 296 12 (C 203 213 225) 0
            $s3 = New-HmiCircle $screen 'StopLatchedLamp' 80 296 12 $red 0
            Add-HmiVisibleDyn $s3 'MotorTags.SafeStopLatched'
            $null = New-HmiText $screen 'StopLatchedText' 'STOP LATCHED' 106 284 360 26 $ink 11 $true

            $null = New-HmiText $screen 'StateHint' 'The stop latches on any fault or safe-stop request. It clears only when the input is clean and ready.' 80 350 380 60 $muted 9 $false

            $null = New-HmiRect $screen 'CardConditions' 520 120 464 400 $card $line 1
            $null = New-HmiText $screen 'ConditionsCaption' 'CONDITIONS' 540 136 420 20 $muted 9 $true
            $null = New-HmiText $screen 'Cond1' '1   Setpoint within MIN and MAX' 540 172 420 24 $ink 10 $false
            $null = New-HmiText $screen 'Cond2' '2   Change per cycle below MAX RATE' 540 206 420 24 $ink 10 $false
            $null = New-HmiText $screen 'Cond3' '3   Fault latches the stop until acknowledged' 540 240 420 24 $ink 10 $false
            $null = New-HmiText $screen 'Cond4' '4   Restart only when the input is clean and ready' 540 274 420 24 $ink 10 $false
            $null = New-HmiText $screen 'Cond5' '5   Motor enable is forced off while latched' 540 308 420 24 $ink 10 $false
            $null = New-HmiText $screen 'ConditionsHint' 'Live values and the acknowledge button are on AdvancedInputs.' 540 360 420 40 $muted 9 $false

            $null = New-HmiButton $screen 'AckButton' 'ACKNOWLEDGE' 520 450 220 56 $accent $white 12
            $null = New-HmiButton $screen 'BackButton' 'BACK TO MENU' 760 450 224 56 $dark $white 12
            $null = New-HmiText $screen 'Footer' 'Safety standard  -  FC_SafetyStandard_AdvInput' 40 560 700 24 (C 148 163 184) 9 $false
        }

        default { return (New-NativeFail 'validation_error' "unknown screen '$name'.") }
    }

    # Deliberately NOT saved: persistence is the caller's decision (save_project).
    $count = @($screen.ScreenItems).Count
    return (New-NativeOk @{
            screen = $name
            items = $count
            saved = $false
            note = 'Changes are held in memory. Call save_project to persist them.'
            navWiring = 'Navigation buttons are created but their Click action must be assigned in TIA (Events -> Click -> ChangeScreen); Openness exposes the handler script as read-only.'
        })
} $null 'hmi'

# tia_portal_save: save the bound project (native Project.Save, no elicitation round-trip)
Register-Tool 'tia_portal_save' 'Save the bound project to disk with Openness Project.Save(). Returns the project path and the on-disk size afterwards.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $proj = $envCtx.project
    $path = [string]$proj.Path
    $proj.Save()
    $size = $null
    try { $size = (Get-Item -LiteralPath $path).Length } catch { }
    return (New-NativeOk @{ saved = $true; path = $path; sizeBytes = $size })
} $null 'project'

# tia_portal_set_start_screen: choose the HMI start screen
Register-Tool 'tia_portal_set_start_screen' 'Set the HMI start screen (the screen shown first at runtime).' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string'; description = 'Existing screen name (e.g. MainMenu).' }
    }
    required = @('screenName')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $name = [string]$toolArgs.screenName
    if (-not (@($hmi.Screens | Where-Object { $_.Name -eq $name }).Count)) { return (New-NativeFail 'validation_error' "screen '$name' not found.") }
    $tried = @()
    $rs = $null
    try { $rs = $hmi.RuntimeSettings } catch { $tried += "runtimeSettings: $($_.Exception.Message)" }
    if ($rs) {
        $prev = ''
        try { $prev = [string]$rs.GetAttribute('StartScreen') } catch { }
        try { $rs.StartScreen = $name; return (New-NativeOk @{ screen = $name; previous = $prev; via = 'runtimeSettings.property'; saved = $false }) }
        catch { $tried += "runtimeSettings.property: $($_.Exception.Message)" }
        try { $rs.SetAttribute('StartScreen', $name); return (New-NativeOk @{ screen = $name; previous = $prev; via = 'runtimeSettings.attribute'; saved = $false }) }
        catch { $tried += "runtimeSettings.attribute: $($_.Exception.Message)" }
    }
    return (New-NativeFail 'runtime' ("Could not set the start screen. " + ($tried -join ' | ')))
} $null 'hmi'

# Find a screen by name, including screens nested in screen groups/folders.
function Find-HmiScreenRecursive($container, [string]$screenName, [int]$depth) {
    if ($null -eq $container -or $depth -gt 6) { return $null }
    try {
        $screensProp = $container.GetType().GetProperty('Screens')
        if ($screensProp) {
            foreach ($s in @($screensProp.GetValue($container, $null))) {
                if ($s.Name -eq $screenName) { return $s }
            }
        }
        foreach ($p in $container.GetType().GetProperties()) {
            if ($p.Name -notmatch 'Group|Folder') { continue }
            $groups = $p.GetValue($container, $null)
            if ($null -eq $groups) { continue }
            foreach ($g in @($groups)) {
                $found = Find-HmiScreenRecursive $g $screenName ($depth + 1)
                if ($null -ne $found) { return $found }
            }
        }
    } catch { }
    return $null
}

# tia_portal_hmi_probe: read-only inspection of Unified screen items, tag tables and connections
Register-Tool 'tia_portal_hmi_probe' 'Read-only inspection of a Unified HMI screen item: item type, composition names (events/dynamizations), attribute names, plus the tag tables and connections.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string'; description = 'Screen holding the item (required with itemName).' }
        itemName = @{ type = 'string'; description = 'Item to inspect (optional).' }
        listTypes = @{ type = 'string'; description = 'Regex; returns matching type names from the WinCCUnified assembly (e.g. EventHandler|Screen).' }
        describeType = @{ type = 'string'; description = 'Full type name; returns its public properties and methods.' }
        hmiAttributes = @{ type = 'boolean'; description = 'List the HMI software attribute names (looks for the start screen property).' }
        deviceAttributes = @{ type = 'boolean'; description = 'List the HMI device and device-item attribute names.' }
    }
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $out = @{}

    $tables = @()
    $targetedProbe = ($toolArgs.screenName -and $toolArgs.itemName) -or $toolArgs.listTypes -or $toolArgs.describeType -or $toolArgs.hmiAttributes -or $toolArgs.deviceAttributes
    try {
      if (-not $targetedProbe) {
        foreach ($tt in @($hmi.TagTables)) {
            $tags = @()
            foreach ($tg in @($tt.Tags)) {
                $attrs = Get-AttributeMap $tg
                $tags += @{ name = [string]$tg.Name; attributes = $attrs }
            }
            $tables += @{ name = [string]$tt.Name; tags = $tags }
        }
      }
    } catch { $out.tagTablesError = $_.Exception.Message }
    $out.tagTables = $tables

    $conns = @()
    try {
      if (-not $targetedProbe) {
        foreach ($c in @($hmi.Connections)) { $conns += @{ name = [string]$c.Name; attributes = (Get-AttributeMap $c) } }
      }
    } catch { $out.connectionsError = $_.Exception.Message }
    $out.connections = $conns

    if ($toolArgs.listTypes) {
        $asm = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Siemens.Engineering.WinCCUnified' } | Select-Object -First 1
        if ($null -eq $asm) { return (New-NativeFail 'runtime' 'WinCCUnified assembly is not loaded yet; bind a project with an HMI first.') }
        $rx = [regex][string]$toolArgs.listTypes
        $types = @()
        try { $types = @($asm.GetTypes()) }
        catch [System.Reflection.ReflectionTypeLoadException] { $types = @($_.Exception.Types | Where-Object { $null -ne $_ }) }
        $out.types = @($types | Where-Object { $rx.IsMatch([string]$_.FullName) } | ForEach-Object { [string]$_.FullName } | Sort-Object)
    }

    if ($toolArgs.hmiAttributes) {
        $out.hmiAttributes = @($hmi.GetAttributeInfos() | ForEach-Object { [string]$_.Name })
        $out.hmiType = $hmi.GetType().FullName
        $out.hmiProperties = @($hmi.GetType().GetProperties() | ForEach-Object { [string]$_.Name })
    }

    if ($toolArgs.deviceAttributes) {
        $dev = $null
        foreach ($d in $envCtx.project.Devices) {
            foreach ($di in $d.DeviceItems) { if (Find-HmiSoftware $di) { $dev = $d; break } }
            if ($dev) { break }
        }
        if ($dev) {
            $out.device = @{ name = [string]$dev.Name; attributes = @($dev.GetAttributeInfos() | ForEach-Object { [string]$_.Name }) }
            $items = @()
            foreach ($di in @($dev.DeviceItems)) {
                $items += @{ name = [string]$di.Name; attributes = @($di.GetAttributeInfos() | ForEach-Object { [string]$_.Name }) }
            }
            $out.deviceItems = $items
        }
    }

    if ($toolArgs.describeType) {
        $asm = [AppDomain]::CurrentDomain.GetAssemblies() | Where-Object { $_.GetName().Name -eq 'Siemens.Engineering.WinCCUnified' } | Select-Object -First 1
        if ($null -eq $asm) { return (New-NativeFail 'runtime' 'WinCCUnified assembly is not loaded yet.') }
        $ty = $asm.GetType([string]$toolArgs.describeType)
        if ($null -eq $ty) { return (New-NativeFail 'validation_error' "type '$($toolArgs.describeType)' not found.") }
        $props = @($ty.GetProperties() | ForEach-Object { @{ name = $_.Name; type = [string]$_.PropertyType.Name; canWrite = $_.CanWrite } })
        $methods = @($ty.GetMethods() | Where-Object { -not $_.IsSpecialName } | ForEach-Object {
                @{ name = $_.Name; returns = [string]$_.ReturnType.Name; params = @($_.GetParameters() | ForEach-Object { "$([string]$_.ParameterType.Name) $($_.Name)" }) }
            })
        $out.type = @{ name = [string]$ty.FullName; base = [string]$ty.BaseType; properties = $props; methods = $methods; events = @($ty.GetEvents() | ForEach-Object { @{ name = $_.Name; handler = [string]$_.EventHandlerType.Name } }) }
    }

    if ($toolArgs.screenName -and $toolArgs.itemName) {
        $screen = Find-HmiScreenRecursive $hmi ([string]$toolArgs.screenName) 0
        if (-not $screen) { return (New-NativeFail 'validation_error' "screen '$($toolArgs.screenName)' not found.") }
        $item = @($screen.ScreenItems | Where-Object { $_.Name -eq $toolArgs.itemName }) | Select-Object -First 1
        if (-not $item) { return (New-NativeFail 'validation_error' "item '$($toolArgs.itemName)' not found on '$($toolArgs.screenName)'.") }
        $out.item = @{
            name = [string]$item.Name
            type = $item.GetType().FullName
            compositions = @($item.GetCompositionInfos() | ForEach-Object { [string]$_.Name })
            attributes = @($item.GetAttributeInfos() | ForEach-Object { [string]$_.Name })
        }
        # Read the values of the attributes that actually drive IO-field behaviour,
        # plus the contents of the dynamization/event compositions. Values are
        # stringified so they can travel through JSON-RPC unchanged.
        $values = @{}
        foreach ($an in @('ProcessValue', 'IOFieldType', 'InputBehavior', 'OutputFormat', 'BackColor', 'Authorization', 'Enabled', 'Visible', 'RequireExplicitUnlock', 'ShowInputHint')) {
            try {
                $v = $item.GetAttribute($an)
                if ($null -eq $v) { $values[$an] = $null }
                elseif ($v -is [string] -or $v -is [ValueType]) { $values[$an] = [string]$v }
                else {
                    $nested = @{}
                    try {
                        foreach ($ai2 in $v.GetAttributeInfos()) {
                            $nn = [string]$ai2.Name
                            $v2 = $v.GetAttribute($nn)
                            $nested[$nn] = if ($null -eq $v2) { $null } else { [string]$v2 }
                        }
                    } catch { }
                    $values[$an] = if ($nested.Count) { $nested } else { $v.GetType().FullName }
                }
            } catch { $values[$an] = "ERROR: $($_.Exception.Message)" }
        }
        $out.item.attributeValues = $values
        $details = @{}
        foreach ($cn in @('Dynamizations', 'EventHandlers', 'PropertyEventHandlers', 'Thresholds')) {
            $entries = @()
            try {
                $prop = $item.GetType().GetProperty($cn)
                $coll = if ($prop) { $prop.GetValue($item, $null) } else { $null }
                foreach ($e in @($coll)) {
                    $info = @{ type = $e.GetType().FullName }
                    try { $info.name = [string]$e.Name } catch { }
                    foreach ($pn in @('PropertyName', 'Tag', 'PlcTag', 'ScriptCode')) {
                        try {
                            $pp = $e.GetType().GetProperty($pn)
                            if ($pp) { $pv = $pp.GetValue($e, $null); if ($null -ne $pv) { $info[$pn] = [string]$pv } }
                        } catch { }
                    }
                    try {
                        $av = @{}
                        foreach ($ai in $e.GetAttributeInfos()) {
                            $n = [string]$ai.Name
                            $val = $e.GetAttribute($n)
                            if ($null -eq $val) { $av[$n] = $null }
                            elseif ($val -is [string] -or $val -is [ValueType]) { $av[$n] = [string]$val }
                            else {
                                $nested = @{}
                                try {
                                    foreach ($ai2 in $val.GetAttributeInfos()) {
                                        $nn = [string]$ai2.Name
                                        $v2 = $val.GetAttribute($nn)
                                        $nested[$nn] = if ($null -eq $v2) { $null } else { [string]$v2 }
                                    }
                                    foreach ($pn in @('ScriptCode', 'GlobalDefinitionAreaScriptCode')) {
                                        try {
                                            $pi2 = $val.GetType().GetProperty($pn)
                                            if ($pi2) {
                                                $pv = $pi2.GetValue($val, $null)
                                                if ($null -ne $pv) { $nested[$pn] = [string]$pv }
                                            }
                                        } catch { $nested[$pn] = "ERROR: $($_.Exception.Message)" }
                                    }
                                    foreach ($pn in @('ScriptCode', 'GlobalDefinitionAreaScriptCode')) {
                                        if ($nested.ContainsKey($pn)) { continue }
                                        try { $nested[$pn] = [string]$val.$pn } catch { $nested[$pn] = "ERROR2: $($_.Exception.Message)" }
                                    }
                                } catch { }
                                $av[$n] = if ($nested.Count) { $nested } else { [string]$val }
                            }
                        }
                        $info.attributes = $av
                    } catch { }
                    $entries += $info
                }
            } catch { $entries = @(@{ error = $_.Exception.Message }) }
            $details[$cn] = $entries
        }
        $out.item.compositionDetails = $details
    }
    return (New-NativeOk $out)
} $null 'hmi'

# tia_portal_hmi_screen_list: every screen name reachable from the HMI target.
Register-Tool 'tia_portal_hmi_screen_list' 'List all Unified HMI screen names (recursively through groups) so bulk dumps can be batched.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $names = New-Object System.Collections.Generic.List[string]
    $walk = {
        param($container, $depth)
        if ($null -eq $container -or $depth -gt 6) { return }
        try {
            $screensProp = $container.GetType().GetProperty('Screens')
            if ($screensProp) {
                foreach ($s in @($screensProp.GetValue($container, $null))) { $names.Add([string]$s.Name) }
            }
            foreach ($p in $container.GetType().GetProperties()) {
                if ($p.Name -notmatch 'Group|Folder') { continue }
                foreach ($g in @($p.GetValue($container, $null))) { if ($g) { & $walk $g ($depth + 1) } }
            }
        } catch { }
    }
    & $walk $hmi 0
    return (New-NativeOk @{ count = $names.Count; screens = @($names) })
} $null 'hmi'

# tia_portal_hmi_screen_dump: lean read-only dump of every item on one screen.
# Unlike tia_portal_hmi_probe it never enumerates tag tables, so it is meant for
# bulk usage analysis (item -> property -> dynamization type/tag).
Register-Tool 'tia_portal_hmi_screen_dump' 'Read-only dump of every item on one Unified screen with its compositions and dynamizations (tag/script). Skips tag-table enumeration so it stays fast.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string'; description = 'Screen name (required).' }
    }
    required = @('screenName')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $screen = Find-HmiScreenRecursive $hmi ([string]$toolArgs.screenName) 0
    if (-not $screen) { return (New-NativeFail 'validation_error' "screen '$($toolArgs.screenName)' not found.") }
    $items = @()
    foreach ($it in @($screen.ScreenItems)) {
        $rec = [ordered]@{
            name = [string]$it.Name
            type = $it.GetType().FullName
            compositions = @()
            dynamizations = @()
        }
        try { $rec.compositions = @($it.GetCompositionInfos() | ForEach-Object { [string]$_.Name }) } catch { $rec.compositionsError = $_.Exception.Message }
        try {
            $prop = $it.GetType().GetProperty('Dynamizations')
            $coll = if ($prop) { $prop.GetValue($it, $null) } else { $null }
            $dyns = @()
            foreach ($d in @($coll)) {
                $e = [ordered]@{ type = $d.GetType().FullName; name = $null; attributes = [ordered]@{} }
                try { $e.name = [string]$d.Name } catch { }
                try {
                    foreach ($ai in $d.GetAttributeInfos()) {
                        $n = [string]$ai.Name
                        try { $v = $d.GetAttribute($n) } catch { $v = $null }
                        if ($null -eq $v) { $e.attributes[$n] = $null }
                        elseif ($v -is [string] -or $v -is [ValueType]) { $e.attributes[$n] = [string]$v }
                        else {
                            $tmp = [ordered]@{}
                            foreach ($pn in @('Tag', 'PlcTag', 'ScriptCode')) {
                                try { $pv = $v.$pn; if ($null -ne $pv) { $tmp[$pn] = [string]$pv } } catch { }
                            }
                            $e.attributes[$n] = if ($tmp.Count) { $tmp } else { [string]$v }
                        }
                    }
                } catch { $e.attributesError = $_.Exception.Message }
                $dyns += $e
            }
            $rec.dynamizations = $dyns
        } catch { $rec.dynamizationsError = $_.Exception.Message }
        $items += $rec
    }
    return (New-NativeOk @{ screen = [string]$screen.Name; itemCount = $items.Count; items = $items })
} $null 'hmi'

# tia_portal_hmi_tag_shape: reflect one HMI tag object (properties + compositions).
Register-Tool 'tia_portal_hmi_tag_shape' 'Read-only: list an HMI tag object''s public properties and composition names, to discover its structure members.' @{
    type = 'object'
    properties = @{
        tableName = @{ type = 'string' }
        tagName = @{ type = 'string' }
    }
    required = @('tableName', 'tagName')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $tt = @($hmi.TagTables | Where-Object { $_.Name -eq [string]$toolArgs.tableName }) | Select-Object -First 1
    if (-not $tt) { return (New-NativeFail 'validation_error' 'table not found') }
    $tg = @($tt.Tags | Where-Object { $_.Name -eq [string]$toolArgs.tagName }) | Select-Object -First 1
    if (-not $tg) { return (New-NativeFail 'validation_error' 'tag not found') }
    $props = @()
    foreach ($p in $tg.GetType().GetProperties()) {
        $v = $null
        try { $v = $p.GetValue($tg, $null) } catch { }
        $desc = if ($null -eq $v) { $null } elseif ($v -is [string] -or $v -is [ValueType]) { [string]$v } else { $v.GetType().Name }
        $props += @{ name = $p.Name; type = $p.PropertyType.Name; value = $desc }
    }
    $comps = @()
    try { $comps = @($tg.GetCompositionInfos() | ForEach-Object { [string]$_.Name }) } catch { }
    return (New-NativeOk @{ table = $tt.Name; tag = $tg.Name; type = $tg.GetType().FullName; properties = $props; compositions = $comps })
} $null 'hmi'

# tia_portal_plc_datatype_members: member counts for all PLC controller data types.
Register-Tool 'tia_portal_plc_datatype_members' 'Read-only: count members of every PLC controller data type, including nested structures.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    function Count-Members($t, [int]$depth) {
        if ($null -eq $t -or $depth -gt 8) { return 0 }
        $m = @()
        try { $m = @($t.Members) } catch { }
        if ($m.Count -eq 0) { return 0 }
        $n = 0
        foreach ($x in $m) {
            $n++
            $dt = ''
            try { $dt = [string]$x.DataTypeName } catch { }
            if ($dt) {
                try { $n += (Count-Members $x ($depth + 1)) } catch { }
            }
        }
        return $n
    }
    $out = @()
    $plcs = Get-PlcSoftwares $envCtx.project $null
    foreach ($plc in $plcs) {
        $tg = $plc.TypeGroup
        $groups = @()
        try { $groups = @($tg.Groups) } catch { }
        $all = @()
        foreach ($g in $groups) {
            try { $all += @($g.Types) } catch { }
        }
        try { $all += @($tg.Types) } catch { }
        foreach ($t in $all) {
            $names = @()
            try { $names = @($t.Members | ForEach-Object { [string]$_.Name }) } catch { }
            $out += @{ group = ''; name = [string]$t.Name; memberCount = (Count-Members $t 0); direct = @($names | Select-Object -First 50) }
        }
    }
    return (New-NativeOk @{ typeCount = $out.Count; types = $out })
} $null 'project'

# tia_portal_plc_typegroups: list PLC datatype groups and their type names.
Register-Tool 'tia_portal_plc_typegroups' 'Read-only: list PLC controller datatype groups and type names.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $null
    $out = @()
    foreach ($plc in $plcs) {
        $tg = $plc.TypeGroup
        $groups = @()
        try { $groups = @($tg.Groups) } catch { $groups = @() }
        foreach ($g in $groups) {
            $types = @()
            try { $types = @($g.Types | ForEach-Object { [string]$_.Name }) } catch { $types = @() }
            $out += @{ group = [string]$g.Name; types = $types }
        }
        $rootTypes = @()
        try { $rootTypes = @($tg.Types | ForEach-Object { [string]$_.Name }) } catch { $rootTypes = @() }
        $out += @{ group = 'PLC data types'; types = $rootTypes }
    }
    return (New-NativeOk @{ groups = $out })
} $null 'project'

# tia_portal_plc_shape: fast reflection of the PLC software object for datatype access.
Register-Tool 'tia_portal_plc_shape' 'Read-only: list PLC software properties and compositions related to data types and blocks.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $plcs = Get-PlcSoftwares $envCtx.project $null
    $out = @()
    foreach ($plc in $plcs) {
        $props = @()
        foreach ($p in $plc.GetType().GetProperties()) {
            if ($p.Name -match 'Type|Data|Block|Folder') {
                $v = $null
                try { $v = $p.GetValue($plc, $null) } catch { }
                $props += @{ name = $p.Name; type = $p.PropertyType.Name;
                             value = if ($null -eq $v) { $null } elseif ($v -is [string] -or $v -is [ValueType]) { [string]$v } else { $v.GetType().Name } }
            }
        }
        $comps = @()
        try { $comps = @($plc.GetCompositionInfos() | ForEach-Object { [string]$_.Name }) } catch { }
        $out += @{ plc = [string]$plc.Name; type = $plc.GetType().FullName; properties = $props; compositions = $comps }
    }
    return (New-NativeOk @{ plcs = $out })
} $null 'project'

# tia_portal_hmi_shape: fast reflection of the HMI software object.
Register-Tool 'tia_portal_hmi_shape' 'Read-only: list HMI object properties and compositions that look relevant to data types and tag tables.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $props = @()
    foreach ($p in $hmi.GetType().GetProperties()) {
        if ($p.Name -match 'Type|Data|Tag|Struct') {
            $v = $null
            try { $v = $p.GetValue($hmi, $null) } catch { }
            $props += @{ name = $p.Name; type = $p.PropertyType.Name;
                         value = if ($null -eq $v) { $null } elseif ($v -is [string] -or $v -is [ValueType]) { [string]$v } else { $v.GetType().Name } }
        }
    }
    $comps = @()
    try { $comps = @($hmi.GetCompositionInfos() | ForEach-Object { [string]$_.Name }) } catch { }
    $attrs = @()
    try {
        foreach ($ai in $hmi.GetAttributeInfos()) {
            $n = [string]$ai.Name
            $v = $null
            try { $v = $hmi.GetAttribute($n) } catch { }
            $attrs += @{ name = $n; value = if ($null -eq $v) { $null } else { [string]$v } }
        }
    } catch { }
    $rt = @()
    try {
        $rs = $hmi.RuntimeSettings
        foreach ($ai in $rs.GetAttributeInfos()) {
            $n = [string]$ai.Name
            $v = $null
            try { $v = $rs.GetAttribute($n) } catch { }
            $rt += @{ name = $n; value = if ($null -eq $v) { $null } else { [string]$v } }
        }
    } catch { }
    return (New-NativeOk @{ type = $hmi.GetType().FullName; properties = $props; compositions = $comps; attributes = $attrs; runtimeSettings = $rt })
} $null 'hmi'

# tia_portal_hmi_powertag_fast: count HMI PowerTag elements by datatype grouping.
Register-Tool 'tia_portal_hmi_powertag_fast' 'Read-only: count HMI tag elements (PowerTags) by table and tag family. Walks UDT members only once per datatype.' @{
    type = 'object'
    properties = @{
        tableName = @{ type = 'string'; description = 'Optional: restrict to one tag table.' }
    }
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi

    function Get-LeafCount($tag, [int]$depth) {
        if ($null -eq $tag -or $depth -gt 8) { return 1 }
        $members = @()
        try { $members = @($tag.Members) } catch { }
        if ($members.Count -eq 0) { return 1 }
        $n = 0
        foreach ($m in $members) { $n += (Get-LeafCount $m ($depth + 1)) }
        return $n
    }

    $all = @()
    $repObjs = @{}
    $repName = @{}
    foreach ($tt in @($hmi.TagTables)) {
        if ($toolArgs.tableName -and $tt.Name -ne [string]$toolArgs.tableName) { continue }
        foreach ($tg in @($tt.Tags)) {
            $nm = [string]$tg.Name
            $ty = ''
            $dt = ''
            try { $ty = [string]$tg.TagType } catch { }
            try { $dt = [string]$tg.DataType } catch { }
            $all += [ordered]@{ table = [string]$tt.Name; name = $nm; tagType = $ty; dataType = $dt }
            if ($ty -eq 'UDT' -and -not $repObjs.ContainsKey($dt)) {
                $repObjs[$dt] = $tg
                $repName[$dt] = $nm
            }
        }
    }

    $counts = @{}
    foreach ($dt in $repObjs.Keys) { $counts[$dt] = Get-LeafCount $repObjs[$dt] 0 }

    $byTable = @{}
    $byFamily = @{}
    $byType = @{}
    foreach ($r in $all) {
        $n = 1
        if ($r.tagType -eq 'UDT' -and $counts.ContainsKey($r.dataType)) { $n = [int]$counts[$r.dataType] }
        if (-not $byTable.ContainsKey($r.table)) { $byTable[$r.table] = @{ tags = 0; powerTags = 0 } }
        $byTable[$r.table].tags++
        $byTable[$r.table].powerTags += $n
        $fam = $r.name -replace '\{.*$', ''
        if (-not $byFamily.ContainsKey($fam)) { $byFamily[$fam] = @{ tags = 0; powerTags = 0; dataType = $r.dataType } }
        $byFamily[$fam].tags++
        $byFamily[$fam].powerTags += $n
        if (-not $byType.ContainsKey($r.dataType)) { $byType[$r.dataType] = @{ tags = 0; perTag = $n; powerTags = 0; representative = $repName[$r.dataType] } }
        $byType[$r.dataType].tags++
        $byType[$r.dataType].powerTags += $n
    }

    $tableOut = @(); foreach ($k in $byTable.Keys) { $tableOut += @{ table = $k; tags = $byTable[$k].tags; powerTags = $byTable[$k].powerTags } }
    $famOut = @(); foreach ($k in $byFamily.Keys) { $famOut += @{ family = $k; dataType = $byFamily[$k].dataType; tags = $byFamily[$k].tags; powerTags = $byFamily[$k].powerTags } }
    $typeOut = @(); foreach ($k in $byType.Keys) { $typeOut += @{ dataType = $k; tags = $byType[$k].tags; perTag = $byType[$k].perTag; powerTags = $byType[$k].powerTags; representative = $byType[$k].representative } }
    return (New-NativeOk @{ topLevelTags = $all.Count; distinctTypes = $counts.Count;
                            tables = @($tableOut | Sort-Object powerTags -Descending);
                            families = @($famOut | Sort-Object powerTags -Descending);
                            dataTypes = @($typeOut | Sort-Object powerTags -Descending) })
} $null 'hmi'

# tia_portal_hmi_tag_usage: classify every tag of an HMI tag table as used/unused.
# Delegates the offline evidence analysis to tools/hmi_tag_usage.py.
Register-Tool 'tia_portal_hmi_tag_usage' 'Analyse one HMI tag table and return its unused tags. Combines TIA cross-references (optional), screen item dumps, script text from all HMI rdf files, global scripts and faceplate interface bindings. Read-only.' @{
    type = 'object'
    properties = @{
        tableName = @{ type = 'string'; description = 'Exact HMI tag table name, e.g. COUNTERS or Default tag table.' }
        cacheDir = @{ type = 'string'; description = 'Directory holding the cached screen dumps and script data.' }
        crossrefFile = @{ type = 'string'; description = 'Optional JSONL file with read_cross_references results for this table.' }
    }
    required = @('tableName')
} {
    param($envCtx, $toolArgs)
    $pyScript = Join-Path $PSScriptRoot 'tools\hmi_tag_usage.py'
    if (-not (Test-Path -LiteralPath $pyScript)) {
        return (New-NativeFail 'validation_error' "analyser script not found: $pyScript")
    }
    $cache = [string]$toolArgs.cacheDir
    if (-not $cache) { $cache = Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\cache' }
    $projPath = ''
    try { $projPath = [string]$envCtx.project.Path.FullName } catch { }
    $xref = [string]$toolArgs.crossrefFile

    $psi = New-Object System.Diagnostics.ProcessStartInfo
    $psi.FileName = 'python'
    $psi.Arguments = '"' + $pyScript + '" --table-name "' + [string]$toolArgs.tableName + '" --cache-dir "' + $cache + '" --project "' + $projPath + '"'
    if ($xref) { $psi.Arguments += ' --crossref "' + $xref + '"' }
    $psi.UseShellExecute = $false
    $psi.RedirectStandardOutput = $true
    $psi.RedirectStandardError = $true
    $psi.WorkingDirectory = Split-Path -Parent $pyScript
    $proc = New-Object System.Diagnostics.Process
    $proc.StartInfo = $psi
    $null = $proc.Start()
    $stdout = $proc.StandardOutput.ReadToEnd()
    $stderr = $proc.StandardError.ReadToEnd()
    $proc.WaitForExit()
    if ($proc.ExitCode -ne 0) {
        return (New-NativeFail 'tool_error' ("analyser failed: " + $stderr.Substring(0, [Math]::Min(500, $stderr.Length))))
    }
    try {
        $obj = $stdout | ConvertFrom-Json
    } catch {
        return (New-NativeFail 'tool_error' 'analyser did not return valid JSON')
    }
    return (New-NativeOk $obj)
} $null 'hmi'

# tia_portal_hmi_other_tags: count tag collections outside the tag tables.
Register-Tool 'tia_portal_hmi_other_tags' 'Read-only: count HMI system tags and the HMI Tags composition, which are not part of any tag table.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $sys = @()
    try { $sys = @($hmi.SystemTags | ForEach-Object { [string]$_.Name }) } catch { }
    $all = @()
    try { $all = @($hmi.Tags | ForEach-Object { [string]$_.Name }) } catch { }
    return (New-NativeOk @{ systemTagCount = $sys.Count; systemTags = @($sys | Select-Object -First 60);
                            hmiTagsCount = $all.Count; hmiTags = @($all | Select-Object -First 60) })
} $null 'hmi'

# tia_portal_hmi_tagtable_list: lean listing of HMI tag tables and their tag names.
Register-Tool 'tia_portal_hmi_tagtable_list' 'Read-only: list HMI tag tables with their tag names only (no attributes), for fast table selection.' @{
    type = 'object'
    properties = @{}
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $tables = @()
    foreach ($tt in @($hmi.TagTables)) {
        $names = @()
        foreach ($tg in @($tt.Tags)) { $names += [string]$tg.Name }
        $tables += @{ name = [string]$tt.Name; count = $names.Count; tags = $names }
    }
    return (New-NativeOk @{ tableCount = $tables.Count; tables = $tables })
} $null 'hmi'

# tia_portal_hmi_item_shape: fast reflection of one item's properties and composition accessors.
Register-Tool 'tia_portal_hmi_item_shape' 'Read-only: list one screen item''s public property names and methods that mention Composition or Tag.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string' }
        itemName = @{ type = 'string' }
    }
    required = @('screenName', 'itemName')
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $sc = Find-HmiScreenRecursive $hmi ([string]$toolArgs.screenName) 0
    if (-not $sc) { return (New-NativeFail 'validation_error' 'screen not found') }
    $it = @($sc.ScreenItems | Where-Object { $_.Name -eq [string]$toolArgs.itemName }) | Select-Object -First 1
    if (-not $it) { return (New-NativeFail 'validation_error' 'item not found') }
    $props = @($it.GetType().GetProperties() | ForEach-Object { $_.Name } | Sort-Object)
    $methods = @($it.GetType().GetMethods() | ForEach-Object { $_.Name } | Where-Object { $_ -match 'Composition|Tag|Dynamiz' } | Sort-Object -Unique)
    $comp = @()
    try { $comp = @($it.GetCompositionInfos() | ForEach-Object { [string]$_.Name + ' :: ' + $_.GetType().FullName }) } catch { }
    return (New-NativeOk @{ type = $it.GetType().FullName; properties = $props; methods = $methods; compositions = $comp })
} $null 'hmi'

# tia_portal_hmi_pressed_tags: read-only dump of button pressed-state tag references.
# PressedStateTags is a separate composition from Dynamizations, so the screen dump
# does not see it. Omit screenName to scan every screen in one call.
Register-Tool 'tia_portal_hmi_pressed_tags' 'Read-only: list the tag references held by the PressedStateTags composition of buttons, for one screen or for all screens.' @{
    type = 'object'
    properties = @{
        screenName = @{ type = 'string'; description = 'Optional screen name; omit to scan all screens.' }
        screenNames = @{ type = 'array'; items = @{ type = 'string' }; description = 'Optional list of screen names; bypasses the tree walk.' }
    }
} {
    param($envCtx, $toolArgs)
    $hmi = $envCtx.hmi
    $targets = @()
    if ($toolArgs.screenNames) {
        foreach ($nm in @($toolArgs.screenNames)) {
            $one = Find-HmiScreenRecursive $hmi ([string]$nm) 0
            if ($one) { $targets += $one }
        }
    }
    elseif ($toolArgs.screenName) {
        $one = Find-HmiScreenRecursive $hmi ([string]$toolArgs.screenName) 0
        if (-not $one) { return (New-NativeFail 'validation_error' "screen '$($toolArgs.screenName)' not found.") }
        $targets = @($one)
    }
    else {
        $found = New-Object System.Collections.Generic.List[object]
        $walk = {
            param($container, $depth)
            if ($null -eq $container -or $depth -gt 6) { return }
            try {
                $sp = $container.GetType().GetProperty('Screens')
                if ($sp) { foreach ($s in @($sp.GetValue($container, $null))) { $found.Add($s) } }
                foreach ($p in $container.GetType().GetProperties()) {
                    if ($p.Name -notmatch 'Group|Folder') { continue }
                    foreach ($g in @($p.GetValue($container, $null))) { if ($g) { & $walk $g ($depth + 1) } }
                }
            } catch { }
        }
        & $walk $hmi 0
        $targets = @($found)
    }
    $refs = @()
    $faceplates = @()
    $errs = @()
    $scanned = 0
    foreach ($sc in $targets) {
        $scanned++
        foreach ($it in @($sc.ScreenItems)) {
          try {
            $tname = $it.GetType().FullName

            # --- button pressed-state tags ---
            $prop = $null
            try { $prop = $it.GetType().GetProperty('PressedStateTags') } catch { }
            if ($prop) {
                try {
                    $coll = $prop.GetValue($it, $null)
                    foreach ($e in @($coll)) {
                        if ($null -eq $e) { continue }
                        $rec = [ordered]@{ screen = [string]$sc.Name; item = [string]$it.Name; attributes = [ordered]@{} }
                        try {
                            foreach ($ai in $e.GetAttributeInfos()) {
                                $n = [string]$ai.Name
                                if ([string]::IsNullOrEmpty($n)) { continue }
                                try { $v = $e.GetAttribute($n) } catch { $v = $null }
                                $rec.attributes[$n] = if ($null -eq $v) { $null } else { [string]$v }
                            }
                        } catch { $rec.attributesError = $_.Exception.Message }
                        $refs += $rec
                    }
                } catch { $script:pressedError = $_.Exception.Message }
            }

            # --- faceplate container interface bindings ---
            if ($tname -match 'FaceplateContainer') {
                $frec = [ordered]@{ screen = [string]$sc.Name; item = [string]$it.Name; type = $tname; properties = [ordered]@{}; parameters = @() }
                try {
                    foreach ($pn in @('FaceplateType', 'TypeName', 'FaceplateName', 'TagPrefix', 'Prefix')) {
                        try { $pv = $it.$pn; if ($null -ne $pv) { $frec.properties[$pn] = [string]$pv } } catch { }
                    }
                    $iprop = $it.GetType().GetProperty('Interface')
                    if ($iprop) {
                        $icoll = $iprop.GetValue($it, $null)
                        foreach ($e in @($icoll)) {
                            if ($null -eq $e) { continue }
                            $pr = [ordered]@{ name = $null; attributes = [ordered]@{} }
                            try { $pr.name = [string]$e.Name } catch { }
                            try {
                                foreach ($ai in $e.GetAttributeInfos()) {
                                    $n = [string]$ai.Name
                                    if ([string]::IsNullOrEmpty($n)) { continue }
                                    try { $v = $e.GetAttribute($n) } catch { $v = $null }
                                    $pr.attributes[$n] = if ($null -eq $v) { $null } else { [string]$v }
                                }
                            } catch { $pr.attributesError = $_.Exception.Message }
                            $frec.parameters += $pr
                        }
                    }
                    else { $frec.interfaceError = 'Interface property not found' }
                } catch { $frec.error = $_.Exception.Message }
                $faceplates += $frec
            }
          } catch { $errs += ([string]$sc.Name + '/' + [string]$it.Name + ': ' + $_.Exception.Message) }
        }
    }
    return (New-NativeOk @{ screenCount = $scanned; refCount = $refs.Count; refs = $refs; faceplateCount = $faceplates.Count; faceplates = $faceplates; pressedError = $script:pressedError; errors = $errs })
} $null 'hmi'

# tia_portal_device_delete: destructive device removal (confirm required)
Register-Tool 'tia_portal_device_delete' 'Delete a device from the bound project. Requires confirm=true. Destructive and not undoable. Supports dryRun.' @{
    type = 'object'
    properties = @{
        deviceName = @{ type = 'string'; description = 'Device name to delete.' }
        confirm = @{ type = 'boolean'; description = 'Must be true to proceed.' }
        dryRun = @{ type = 'boolean'; description = 'Report what would be deleted without deleting it.' }
    }
    required = @('deviceName', 'confirm')
} {
    param($envCtx, $toolArgs)
    $dev = @($envCtx.project.Devices | Where-Object { $_.Name -eq $toolArgs.deviceName }) | Select-Object -First 1
    if (-not $dev) { return (New-NativeFail 'validation_error' "device '$($toolArgs.deviceName)' not found.") }
    if ($toolArgs.dryRun) {
        $sw = ''
        try {
            $svc = Invoke-GetService $dev ([Siemens.Engineering.HW.Features.SoftwareContainer])
            if ($svc -and $svc.Software) { $sw = $svc.Software.Name }
        } catch { }
        return (New-NativeOk @{ dryRun = $true; wouldDelete = [string]$toolArgs.deviceName; typeIdentifier = [string]$dev.TypeIdentifier; software = $sw; changed = $false })
    }
    if (-not $toolArgs.confirm) { return (New-NativeFail 'confirmation_required' 'device_delete requires confirm=true.') }
    $dev.Delete()
    return (New-NativeOk @{ deleted = [string]$toolArgs.deviceName; saved = $false; note = 'Held in memory. Call save_project to persist.' })
} $null 'project'

# ---- Online operations ----
# Talks to the CPU through the attached TIA instance: state, interface selection,
# GoOnline/GoOffline and Download. Two facts shape this code:
#   * GoOnline on a protected CPU needs the certificate prompt answered, so a
#     legitimation handler answers "Trusted" exactly like the GUI does.
#   * Download is only exposed to the client that OWNS the TIA instance. An Attach()ed
#     client gets OnlineProvider + SoftwareContainer only, so download reports that
#     instead of pretending to work.

function Get-PlcDeviceItems($project, [string]$plcName) {
    $list = @()
    foreach ($device in $project.Devices) {
        foreach ($di in $device.DeviceItems) {
            $plc = Find-PlcSoftware $di
            if ($plc) { $list += [pscustomobject]@{ Item = $di; Plc = $plc; Device = $device } }
        }
    }
    if ($plcName) { $list = @($list | Where-Object { $_.Plc.Name -eq $plcName }) }
    return ,$list
}

function Get-OnlineTarget($project, [string]$plcName) {
    $items = Get-PlcDeviceItems $project $plcName
    if ($items.Count -eq 0) { throw "No matching PLC found in the bound project." }
    $t = $items[0]
    $op = Invoke-GetService $t.Item ([Siemens.Engineering.Online.OnlineProvider])
    if (-not $op) { throw "PLC '$($t.Plc.Name)' does not expose an OnlineProvider." }
    $dl = $null
    try { $dl = Invoke-GetService $t.Item ([Siemens.Engineering.Download.DownloadProvider]) } catch { }
    return @{ Item = $t.Item; Plc = $t.Plc; Device = $t.Device; Online = $op; Download = $dl }
}

# ---- F-program (safety) session ----
# Openness manual, "F-related Openness": changes to the F-program are only allowed in
# Offline mode, and when an F-program password is set the user has to be logged on to
# the safety offline program first, otherwise the change raises an exception.
# The password is deliberately NOT a tool argument: it is read from the DPAPI store
# (kind 'safety', see set-project-password.ps1 -Kind safety), so it can never end up in
# a tool call, a transcript or a log. A project without an F-program password needs no
# login at all, and the tool says so instead of asking for one.
function Get-PlcSafetyAdministration($project, [string]$plcName) {
    # Get-PlcDeviceItems returns the list as one object (`,$list`), so no @() wrapper.
    $items = Get-PlcDeviceItems $project $plcName
    if ($items.Count -eq 0) { throw "No matching PLC found in the bound project." }
    $t = $items[0]
    $sa = $null
    try { $sa = Invoke-GetService $t.Item ([Siemens.Engineering.Safety.SafetyAdministration]) } catch { }
    if (-not $sa) { throw "PLC '$($t.Plc.Name)' does not expose SafetyAdministration (Siemens.Engineering.Safety.dll not loaded, or this PLC has no F-capability)." }
    return @{ Item = $t.Item; Plc = $t.Plc; Admin = $sa }
}

function Get-SafetyModificationsPossible($tia) {
    try {
        $gs = Invoke-GetService $tia ([Siemens.Engineering.Safety.GlobalSettings])
        if (-not $gs) { return $null }
        # Not a CLR property: the service exposes "Boolean SafetyModificationsPossible()"
        # and "Void SafetyModificationsPossible(Boolean)". Reading it as a property returns
        # both method overloads, and [bool] of that signature text is always $true.
        return [bool]$gs.SafetyModificationsPossible()
    } catch { return $null }
}

function Set-SafetyModificationsPossible($tia, [bool]$value) {
    $gs = Invoke-GetService $tia ([Siemens.Engineering.Safety.GlobalSettings])
    if (-not $gs) { throw "This TIA Portal instance does not expose the Safety GlobalSettings service." }
    $gs.SafetyModificationsPossible($value)
    return [bool]$gs.SafetyModificationsPossible()
}

Register-Tool 'tia_portal_safety_login' 'Inspect and control the F-program (safety) session of the PLC: status, login/logoff to the safety offline program, lock/unlock safety modifications. The F-program password is never a tool argument; it is read from the DPAPI store written by set-project-password.ps1 -Kind safety, so it never appears in a transcript.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('status', 'login', 'logoff', 'lock', 'unlock'); description = 'status (default) reports the F-program state; login uses the stored safety password; lock/unlock set TIA SafetyModificationsPossible.' }
        plcName   = @{ type = 'string'; description = 'PLC name. Defaults to the first PLC in the project.' }
    }
} {
    param($envCtx, $toolArgs)
    $op = 'status'
    if ($toolArgs.operation) { $op = [string]$toolArgs.operation }
    $plcName = ''
    if ($toolArgs.plcName) { $plcName = [string]$toolArgs.plcName }

    $info = Get-PlcSafetyAdministration $envCtx.project $plcName
    $sa = $info.Admin

    if ($op -eq 'lock' -or $op -eq 'unlock') {
        if ($script:readOnly) {
            return New-NativeFail 'read-only' "'$op' changes whether the safety program may be edited, so it is refused in read-only mode."
        }
        $want = ($op -eq 'unlock')
        # [void]: a leaked return value would be emitted before the JSON reply.
        $applied = [bool](Set-SafetyModificationsPossible $envCtx.tia $want)
        Write-Log 'INFO' "safety: SafetyModificationsPossible set to $applied for '$($info.Plc.Name)'"
    }

    $path = Get-BoundProjectPath
    $result = [ordered]@{
        action                      = $op
        plc                         = [string]$info.Plc.Name
        passwordSet                 = [bool]$sa.IsSafetyOfflineProgramPasswordSet
        loggedOn                    = [bool]$sa.IsLoggedOnToSafetyOfflineProgram
        safetyModificationsPossible = Get-SafetyModificationsPossible $envCtx.tia
        runtimeGroups               = 0
        safetyPasswordStored        = $false
        message                     = ''
    }
    try { $result.runtimeGroups = @($sa.RuntimeGroups).Count } catch { }
    if ($path) { $result.safetyPasswordStored = ($null -ne (Get-StoredProjectSecret $path 'safety')) }

    if ($op -eq 'login') {
        if (-not $result.passwordSet) {
            $result.message = 'No F-program password is set for this PLC, so no login is required: F-blocks can be edited without one.'
        } elseif ($result.loggedOn) {
            $result.message = 'Already logged on to the safety offline program.'
        } else {
            $sec = $null
            if ($path) { $sec = Get-StoredProjectSecret $path 'safety' }
            if (-not $sec) {
                return New-NativeFail 'secret-missing' ("No safety password is stored for '$path'. Run: powershell -File set-project-password.ps1 -ProjectPath '<project>.ap21' -Kind safety. The password is never accepted as a tool argument, so it cannot leak into a transcript.")
            }
            try {
                $sa.LoginToSafetyOfflineProgram($sec)
                $result.loggedOn = [bool]$sa.IsLoggedOnToSafetyOfflineProgram
                $result.message = 'Logged on to the safety offline program.'
                Write-Log 'INFO' "safety: logged on to the F-program of '$($info.Plc.Name)'"
            } catch {
                Write-Log 'WARN' "safety: login to the F-program of '$($info.Plc.Name)' failed: $($_.Exception.Message)"
                return New-NativeFail 'safety-login-failed' ("Login to the safety offline program failed: " + $_.Exception.Message)
            } finally {
                $sec = $null
            }
        }
    } elseif ($op -eq 'logoff') {
        if (-not $result.loggedOn) {
            $result.message = 'Not logged on to the safety offline program.'
        } else {
            try {
                $sa.LogoffFromSafetyOfflineProgram()
                $result.loggedOn = [bool]$sa.IsLoggedOnToSafetyOfflineProgram
                $result.message = 'Logged off from the safety offline program.'
                Write-Log 'INFO' "safety: logged off from the F-program of '$($info.Plc.Name)'"
            } catch {
                return New-NativeFail 'safety-logoff-failed' ("Logoff from the safety offline program failed: " + $_.Exception.Message)
            }
        }
    } elseif ($op -eq 'status') {
        if (-not $result.passwordSet) {
            $result.message = 'No F-program password is set: F-blocks can be edited without a login.'
        } elseif ($result.loggedOn) {
            $result.message = 'Logged on to the safety offline program.'
        } else {
            $result.message = 'An F-program password is set and the session is not logged on; editing F-blocks will fail until login succeeds.'
        }
        if ($result.safetyModificationsPossible -eq $false) {
            $result.message += ' Safety modifications are locked (GlobalSettings.SafetyModificationsPossible = false), so no F-change is possible even when logged on.'
        }
    } elseif ($op -eq 'lock' -or $op -eq 'unlock') {
        if ($result.safetyModificationsPossible -eq $false) {
            $result.message = 'Safety modifications are locked: every change to the safety program is refused, regardless of the login state.'
        } else {
            $result.message = 'Safety modifications are allowed according to the project safety settings.'
        }
    }

    return New-NativeOk $result
} $null 'project'

# Answers the certificate prompt the way the GUI's "Trust" button does.
function New-TrustHandler {
    return [Siemens.Engineering.Online.OnlineConfigurationDelegate]{
        param($onlineConfiguration)
        try {
            # TIA may ask for a PLC password instead of (or as well as) a TLS trust
            # decision. Answer that from the per-project store in the dashboard.
            if ($onlineConfiguration.GetType().Name -match 'Password|Credential') {
                [void](Set-LegitimationPassword $onlineConfiguration 'online')
                return
            }
            $p = $onlineConfiguration.GetType().GetProperty('CurrentSelection')
            if ($p -and $p.PropertyType.IsEnum) {
                $p.SetValue($onlineConfiguration, [Enum]::Parse($p.PropertyType, 'Trusted'))
            }
        } catch { }
    }
}

# Picks a PC interface and target interface. Defaults: PLCSIM, then "1 X1", then the
# first available, so a PLCSIM Advanced setup works without arguments.
# Interface names that must never be selected automatically. Picking a virtual adapter
# (a VMware/VirtualBox/Hyper-V NIC, or the PLCSIM "virtual ethernet adapter", which is the
# NIO path and not the PLCSIM Softbus) would send the connection to the wrong place.
$script:virtualAdapterPattern = 'VMware|VirtualBox|Hyper-V|Virtual Ethernet Adapter|Loopback|TAP-|VPN Adapter|Bluetooth'

function Test-VirtualAdapterName([string]$name) {
    if ([string]::IsNullOrWhiteSpace($name)) { return $true }
    return ($name -match $script:virtualAdapterPattern)
}

# Picks a PC interface and a target interface.
#
# Order of preference:
#   1. the interface the caller named explicitly
#   2. PLCSIM by Softbus - an interface called "PLCSIM", or any PLCSIM interface that is
#      not the virtual ethernet adapter (the NIO path)
#   3. an interface in a mode called "Softbus"
#   4. the only physical (non-virtual) interface, when there is exactly one
# Anything else fails closed: an ambiguous or virtual choice is reported instead of
# silently connecting to something nobody asked for.
function Select-OnlineInterface($config, [string]$pcName, [string]$targetName) {
    $pcs = @()
    $pairs = New-Object System.Collections.ArrayList
    try {
        foreach ($mode in $config.Modes) {
            foreach ($p in $mode.PcInterfaces) {
                $pcs += $p
                [void]$pairs.Add([pscustomobject]@{ Mode = [string]$mode.Name; Pc = $p })
            }
        }
    } catch { }
    if ($pcs.Count -eq 0) {
        return @{ Pc = $null; Target = $null; Pcs = @(); Targets = @(); Error = 'TIA Portal reports no PC interface. Is the PLC powered and the interface configured?' }
    }

    $names = @($pcs | ForEach-Object { [string]$_.Name })
    $pc = $null
    $reason = ''

    if ($pcName) {
        $pc = @($pcs | Where-Object { [string]$_.Name -eq $pcName }) | Select-Object -First 1
        if (-not $pc) { $pc = @($pcs | Where-Object { [string]$_.Name -like "*$pcName*" }) | Select-Object -First 1 }
        if (-not $pc) {
            return @{ Pc = $null; Target = $null; Pcs = $pcs; Targets = @(); Names = $names; Error = "No PC interface named '$pcName'. Available: $($names -join '; ')" }
        }
        $reason = 'explicitly requested'
    } else {
        # 2. PLCSIM over Softbus.
        $pc = @($pcs | Where-Object { [string]$_.Name -eq 'PLCSIM' }) | Select-Object -First 1
        if ($pc) { $reason = 'PLCSIM (Softbus)' }
        if (-not $pc) {
            $pc = @($pcs | Where-Object { [string]$_.Name -match 'PLCSIM' -and -not (Test-VirtualAdapterName ([string]$_.Name)) }) | Select-Object -First 1
            if ($pc) { $reason = 'PLCSIM (Softbus)' }
        }
        # 3. an interface that belongs to a Softbus mode.
        if (-not $pc) {
            $hit = @($pairs | Where-Object { $_.Mode -match 'Softbus' -and -not (Test-VirtualAdapterName ([string]$_.Pc.Name)) }) | Select-Object -First 1
            if ($hit) { $pc = $hit.Pc; $reason = "Softbus mode '$($hit.Mode)'" }
        }
        # 4. the only physical interface, when there is exactly one.
        if (-not $pc) {
            $physical = @($pcs | Where-Object { -not (Test-VirtualAdapterName ([string]$_.Name)) })
            if ($physical.Count -eq 1) { $pc = $physical[0]; $reason = 'the only physical interface' }
        }
    }

    if (-not $pc) {
        return @{
            Pc = $null; Target = $null; Pcs = $pcs; Targets = @(); Names = $names
            Error = ("No usable PC interface was selected automatically. Available: $($names -join '; '). " +
                     "Start PLCSIM Advanced for the Softbus path, or pass pcInterface explicitly. " +
                     "Virtual adapters are never chosen automatically.")
        }
    }

    $targets = @()
    try { $targets = @($pc.TargetInterfaces) } catch { }
    $ti = $null
    if ($targetName) { $ti = @($targets | Where-Object { [string]$_.Name -eq $targetName }) | Select-Object -First 1 }
    if (-not $ti) { $ti = @($targets | Where-Object { [string]$_.Name -eq '1 X1' }) | Select-Object -First 1 }
    if (-not $ti) { $ti = @($targets) | Select-Object -First 1 }
    return @{ Pc = $pc; Target = $ti; Pcs = $pcs; Targets = $targets; Names = $names; Reason = $reason; Error = $null }
}

function Format-OperationMessages($res) {
    $out = @()
    try {
        foreach ($m in $res.Messages) {
            $d = ''
            try { $d = [string]$m.GetAttribute('Description') } catch { }
            if (-not $d) { try { $d = [string]$m.GetAttribute('Message') } catch { } }
            if ($d) { $out += $d }
        }
    } catch { }
    return ,$out
}

# Answers download prompts (overwrite, stop modules, ...) the way "Yes to all" does.
function New-DownloadPreHandler($log) {
    return [Siemens.Engineering.Download.DownloadConfigurationDelegate]{
        param($dlCfg)
        try {
            $t = $dlCfg.GetType()
            # Password prompts (PLC master secret, module access, block binding, ...)
            # carry a SetPassword method rather than a CurrentSelection enum.
            if ($t.Name -match 'Password|Credential') {
                if (Set-LegitimationPassword $dlCfg 'download') { [void]$log.Add('password prompt -> stored PLC password') }
                return
            }
            $msg = ''
            try { $msg = [string]$dlCfg.Message } catch { }
            $p = $t.GetProperty('CurrentSelection')
            if ($p -and $p.PropertyType.IsEnum) {
                $names = [Enum]::GetNames($p.PropertyType)
                $pick = $null
                foreach ($cand in @('ConsistentDownload', 'StopAll', 'YesToAll', 'Yes', 'AcceptAll', 'Accept', 'Continue', 'Overwrite', 'Ok', 'Allow')) {
                    if ($names -contains $cand) { $pick = $cand; break }
                }
                if ($pick) {
                    $p.SetValue($dlCfg, [Enum]::Parse($p.PropertyType, $pick))
                    [void]$log.Add("prompt [$msg] -> $pick")
                } else {
                    [void]$log.Add("prompt [$msg] -> choices: $($names -join ', ')")
                }
            }
            $c = $t.GetProperty('Checked')
            if ($c -and $c.PropertyType -eq [bool]) { $c.SetValue($dlCfg, $true) }
        } catch { [void]$log.Add("prompt handler error: $($_.Exception.Message)") }
    }
}

function Get-OnlineStateHint([string]$state) {
    switch ($state) {
        'Incompatible' { return 'The CPU refused the connection as incompatible: on a protected PLC this usually means the confidential PLC configuration password is not configured (TIA GUI: PLC properties > Protection & Security) or the certificate was not trusted.' }
        'Protected' { return 'The CPU requires a higher access level: set the PLC protection access level, or supply the password in the TIA GUI.' }
        'NotReachable' { return 'The CPU did not answer: check the selected PC/target interface and that PLCSIM Advanced (or the real CPU) is running.' }
        default { return '' }
    }
}

Register-Tool 'tia_portal_online' 'Online operations for the bound PLC: state, interfaces, configure, go_online, go_offline, download. Download only works for a TIA instance this process owns; with an attached GUI it reports that limitation. Requires confirm=true for download.' @{
    type = 'object'
    properties = @{
        operation = @{ type = 'string'; enum = @('state', 'interfaces', 'configure', 'go_online', 'go_offline', 'download'); description = 'What to do.' }
        plcName = @{ type = 'string'; description = 'Optional PLC name (defaults to the first PLC).' }
        pcInterface = @{ type = 'string'; description = 'PC interface name, e.g. PLCSIM. Defaults to PLCSIM, then the first available.' }
        targetInterface = @{ type = 'string'; description = 'Target interface name, e.g. "1 X1". Defaults to "1 X1", then the first available.' }
        options = @{ type = 'string'; enum = @('Software', 'Hardware', 'SoftwareOnlyChanges'); description = 'download only: what to transfer (default SoftwareOnlyChanges).' }
        confirm = @{ type = 'boolean'; description = 'download only: must be true to transfer to the CPU.' }
        dryRun = @{ type = 'boolean'; description = 'Report what would happen without changing anything.' }
    }
    required = @('operation')
} {
    param($envCtx, $toolArgs)
    $op = [string]$toolArgs.operation

    $target = $null
    try { $target = Get-OnlineTarget $envCtx.project ([string]$toolArgs.plcName) }
    catch { return (New-NativeFail 'environment' $_.Exception.Message) }

    $cfg = $null
    try { $cfg = $target.Online.Configuration } catch { }

    switch ($op) {
        'state' {
            $configured = $false
            try { $configured = [bool]$cfg.IsConfigured } catch { }
            $selection = ''
            try { $selection = [string]$cfg.CurrentSelection } catch { }
            $state = [string]$target.Online.State
            $result = @{
                plc              = [string]$target.Plc.Name
                state            = $state
                configured       = $configured
                selection        = $selection
                downloadAvailable = ($null -ne $target.Download)
            }
            $hint = Get-OnlineStateHint $state
            if ($hint) { $result.hint = $hint }
            if ($null -eq $target.Download) {
                $result.downloadNote = 'Download is not available for an attached instance: TIA only exposes the DownloadProvider to the client that owns the process.'
            }
            return (New-NativeOk $result)
        }

        'interfaces' {
            $modes = @()
            try {
                foreach ($mode in $cfg.Modes) {
                    $pcs = @()
                    foreach ($p in $mode.PcInterfaces) {
                        $targets = @()
                        try { $targets = @($p.TargetInterfaces | ForEach-Object { [string]$_.Name }) } catch { }
                        $pcs += @{ name = [string]$p.Name; targets = $targets }
                    }
                    $modes += @{ mode = [string]$mode.Name; pcInterfaces = $pcs }
                }
            } catch {
                return (New-NativeFail 'environment' "Could not enumerate the online interfaces: $($_.Exception.Message)")
            }
            $configured = $false
            try { $configured = [bool]$cfg.IsConfigured } catch { }
            return (New-NativeOk @{ plc = [string]$target.Plc.Name; configured = $configured; modes = $modes })
        }

        'configure' {
            $sel = Select-OnlineInterface $cfg ([string]$toolArgs.pcInterface) ([string]$toolArgs.targetInterface)
            if (-not $sel.Target) {
                return (New-NativeFail 'environment' ("No PC/target interface matched. " + [string]$sel.Error))
            }
            if ($toolArgs.dryRun) {
                return (New-NativeOk @{ dryRun = $true; wouldSelect = @{ pcInterface = [string]$sel.Pc.Name; targetInterface = [string]$sel.Target.Name; selectedBecause = [string]$sel.Reason }; changed = $false })
            }
            $ok = $false
            try { $ok = [bool]$cfg.ApplyConfiguration($sel.Target) }
            catch { return (New-NativeFail 'environment' "ApplyConfiguration failed: $($_.Exception.Message)") }
            return (New-NativeOk @{ pcInterface = [string]$sel.Pc.Name; targetInterface = [string]$sel.Target.Name; applied = $ok; configured = [bool]$cfg.IsConfigured })
        }

        'go_online' {
            $handler = New-TrustHandler
            $subscribed = $false
            try { $cfg.add_OnlineLegitimation($handler); $subscribed = $true } catch { }
            try {
                $sel = @{ Pc = $null; Target = $null }
                $configured = $false
                try { $configured = [bool]$cfg.IsConfigured } catch { }
                if (-not $configured) {
                    $sel = Select-OnlineInterface $cfg ([string]$toolArgs.pcInterface) ([string]$toolArgs.targetInterface)
                    if (-not $sel.Target) {
                        return (New-NativeFail 'environment' ("No PC/target interface matched. " + [string]$sel.Error))
                    }
                    [void]$cfg.ApplyConfiguration($sel.Target)
                }
                if ($toolArgs.dryRun) {
                    return (New-NativeOk @{ dryRun = $true; wouldGoOnline = $true; pcInterface = $(if ($sel.Pc) { [string]$sel.Pc.Name } else { '' }); targetInterface = $(if ($sel.Target) { [string]$sel.Target.Name } else { '' }); changed = $false })
                }
                $before = [string]$target.Online.State
                $res = $null
                try { $res = $target.Online.GoOnline() }
                catch { return (New-NativeFail 'environment' "GoOnline failed: $($_.Exception.Message)") }
                Start-Sleep -Milliseconds 800
                $after = [string]$target.Online.State
                $result = @{
                    plc            = [string]$target.Plc.Name
                    goOnlineResult = [string]$res
                    stateBefore    = $before
                    state          = $after
                    online         = ($after -eq 'Online')
                }
                $hint = Get-OnlineStateHint $after
                if ($hint) { $result.hint = $hint }
                return (New-NativeOk $result)
            } finally {
                if ($subscribed) { try { $cfg.remove_OnlineLegitimation($handler) } catch { } }
            }
        }

        'go_offline' {
            if ($toolArgs.dryRun) {
                return (New-NativeOk @{ dryRun = $true; wouldGoOffline = $true; state = [string]$target.Online.State; changed = $false })
            }
            try { $target.Online.GoOffline() }
            catch { return (New-NativeFail 'environment' "GoOffline failed: $($_.Exception.Message)") }
            Start-Sleep -Milliseconds 500
            return (New-NativeOk @{ plc = [string]$target.Plc.Name; state = [string]$target.Online.State })
        }

        'download' {
            if ($null -eq $target.Download) {
                return (New-NativeFail 'environment' "Download is not available here: TIA Portal only exposes the DownloadProvider to the client that OWNS the process. This server attaches to your open GUI, so use the GUI's Download command, or run the download from a script that opens the project itself (see _ref\tia_dl_software_only.ps1). Nothing was changed.")
            }
            $optName = 'SoftwareOnlyChanges'
            if ($toolArgs.options) { $optName = [string]$toolArgs.options }
            $sel = Select-OnlineInterface $cfg ([string]$toolArgs.pcInterface) ([string]$toolArgs.targetInterface)
            if (-not $sel.Target) { return (New-NativeFail 'environment' ("No PC/target interface matched. " + [string]$sel.Error)) }

            if ($toolArgs.dryRun) {
                return (New-NativeOk @{ dryRun = $true; wouldDownload = $true; options = $optName; pcInterface = [string]$sel.Pc.Name; targetInterface = [string]$sel.Target.Name; selectedBecause = [string]$sel.Reason; state = [string]$target.Online.State; changed = $false })
            }
            if (-not $toolArgs.confirm) {
                return (New-NativeFail 'confirmation_required' "download to '$($target.Plc.Name)' requires confirm=true: it overwrites the program in the CPU.")
            }

            $legitLog = New-Object System.Collections.ArrayList
            $legit = New-TrustHandler
            try { $cfg.add_OnlineLegitimation($legit) } catch { }
            $promptLog = New-Object System.Collections.ArrayList
            $pre = New-DownloadPreHandler $promptLog
            $post = [Siemens.Engineering.Download.DownloadConfigurationDelegate]{ param($dlCfg) }
            $sw = [Diagnostics.Stopwatch]::StartNew()
            $res = $null
            try {
                [void]$cfg.ApplyConfiguration($sel.Target)
                $opt = [Enum]::Parse([Siemens.Engineering.Download.DownloadOptions], $optName, $true)
                $res = $target.Download.Download($sel.Target, $pre, $post, $opt)
            } catch {
                return (New-NativeFail 'environment' "Download failed: $($_.Exception.Message)")
            } finally {
                $sw.Stop()
                try { $cfg.remove_OnlineLegitimation($legit) } catch { }
            }

            $messages = Format-OperationMessages $res
            $stateText = ''
            $errors = 0; $warnings = 0
            try { $stateText = [string]$res.State; $errors = [int]$res.ErrorCount; $warnings = [int]$res.WarningCount } catch { }
            $result = @{
                plc            = [string]$target.Plc.Name
                options        = $optName
                state          = $stateText
                errorCount     = $errors
                warningCount   = $warnings
                seconds        = [Math]::Round($sw.Elapsed.TotalSeconds, 1)
                messages       = $messages
                prompts        = @($promptLog)
                onlineState    = [string]$target.Online.State
            }
            if ($errors -gt 0) {
                return (New-NativeFail 'download_failed' ("Download reported $errors error(s): " + (($messages | Select-Object -First 8) -join ' | ')))
            }
            return (New-NativeOk $result)
        }

        default { return (New-NativeFail 'validation_error' "operation '$op' is not supported (state, interfaces, configure, go_online, go_offline, download).") }
    }
} $null 'project'

# ---- Offline documentation search ----
# Searches the local TIA Portal documentation corpus. The corpus is optional: without it
# these tools explain how to point the server at one. Nothing here touches TIA.
#
# Expected layout (what the offline docs downloader produces):
#   <root>\en-US\INDEX.md                      book catalog (markdown table)
#   <root>\en-US\<book folder>\index.csv       page catalog of that book
#   <root>\en-US\<book folder>\<book>_full.md  all pages concatenated as "# <order>. <title>"
# The page catalog (~91k pages) is cached as TSV under %LOCALAPPDATA%\TiaPortalMcp\cache,
# because re-parsing 662 CSVs on every server start would cost seconds for no benefit.

function Get-DocsRoot {
    $cands = @()
    if (-not [string]::IsNullOrWhiteSpace($env:TIA_DOCS_ROOT)) { $cands += $env:TIA_DOCS_ROOT }
    if (-not [string]::IsNullOrWhiteSpace($DocsRoot)) { $cands += $DocsRoot }
    $cands += (Join-Path $script:workspaceRoot 'tia_docs_full')
    $cands += (Join-Path $script:workspaceRoot 'docs')
    # Repo layout: when running the dist copy (dist\tia-portal-mcp\tia-portal-mcp-server.ps1),
    # also find a corpus built at the repo root by scripts\siemens-docs (default <repo>\tia_docs_full).
    # Check up to two ancestors: <dist>\tia_docs_full and <repo>\tia_docs_full.
    try {
        $ancestor = $script:workspaceRoot
        foreach ($lvl in 1..2) {
            $ancestor = Split-Path -Parent $ancestor
            if ([string]::IsNullOrWhiteSpace($ancestor)) { break }
            $cands += (Join-Path $ancestor 'tia_docs_full')
        }
    } catch { }
    if ($env:LOCALAPPDATA) { $cands += (Join-Path $env:LOCALAPPDATA 'TiaPortalMcp\docs') }
    foreach ($c in $cands) {
        if ([string]::IsNullOrWhiteSpace($c)) { continue }
        try { if (Test-Path -LiteralPath $c) { return [System.IO.Path]::GetFullPath($c) } } catch { }
    }
    return $null
}

$script:docsCatalog = $null

function Get-DocsCacheFile([string]$root, [string]$index) {
    try {
        $base = if ($env:LOCALAPPDATA) { Join-Path $env:LOCALAPPDATA 'TiaPortalMcp' } else { Join-Path $script:workspaceRoot '.cache' }
        $dir = Join-Path $base 'cache'
        if (-not (Test-Path -LiteralPath $dir)) { New-Item -ItemType Directory -Path $dir -Force | Out-Null }
        $sha = [System.Security.Cryptography.SHA1]::Create()
        $key = [System.BitConverter]::ToString($sha.ComputeHash([System.Text.Encoding]::UTF8.GetBytes($root.ToLowerInvariant()))).Replace('-', '').Substring(0, 12)
        return (Join-Path $dir "docs-pages-$key.tsv")
    } catch { return $null }
}

function Read-DocsPageCache([string]$cacheFile, [string]$root, [string]$stamp, $books, $pages) {
    if (-not $cacheFile -or -not (Test-Path -LiteralPath $cacheFile)) { return $false }
    $sr = $null
    try {
        $sr = New-Object System.IO.StreamReader($cacheFile, [System.Text.Encoding]::UTF8)
        if ($sr.ReadLine() -ne "v1`t$root`t$stamp") { return $false }
        $line = $null
        while ($null -ne ($line = $sr.ReadLine())) {
            if (-not $line.StartsWith("P`t")) { continue }
            $f = $line.Split("`t")
            if ($f.Count -lt 6) { continue }
            $bi = 0
            if (-not [int]::TryParse($f[1], [ref]$bi)) { continue }
            if ($bi -lt 0 -or $bi -ge $books.Count) { continue }
            $pages.Add([pscustomobject]@{ Book = $bi; Order = $f[2]; Title = $f[3]; Depth = $f[4]; Kb = $f[5] })
        }
        return $true
    } catch {
        return $false
    } finally {
        if ($sr) { $sr.Dispose() }
    }
}

function Write-DocsPageCache([string]$cacheFile, [string]$root, [string]$stamp, $pages) {
    if (-not $cacheFile) { return }
    $sw = $null
    try {
        $sw = New-Object System.IO.StreamWriter($cacheFile, $false, (New-Object System.Text.UTF8Encoding($false)))
        $sw.WriteLine("v1`t$root`t$stamp")
        foreach ($p in $pages) {
            $sw.WriteLine(("P`t{0}`t{1}`t{2}`t{3}`t{4}" -f $p.Book, $p.Order, $p.Title, $p.Depth, $p.Kb))
        }
        Write-Log 'INFO' "docs: page cache written to $cacheFile"
    } catch {
        Write-Log 'WARN' "docs: could not write page cache: $($_.Exception.Message)"
    } finally {
        if ($sw) { $sw.Dispose() }
    }
}

# Builds and caches { Root, Index, Books, Pages }.
function Get-DocsCatalog {
    if ($null -ne $script:docsCatalog) { return $script:docsCatalog }

    $root = Get-DocsRoot
    if (-not $root) { return $null }

    $index = $null
    foreach ($p in @((Join-Path $root 'INDEX.md'), (Join-Path $root 'en-US\INDEX.md'))) {
        if (Test-Path -LiteralPath $p) { $index = $p; break }
    }
    if (-not $index) {
        $found = Get-ChildItem -LiteralPath $root -Recurse -Filter 'INDEX.md' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($found) { $index = $found.FullName }
    }
    if (-not $index) { return $null }

    $base = Split-Path -Parent $index
    $books = @()
    foreach ($line in (Get-Content -LiteralPath $index -ErrorAction SilentlyContinue)) {
        if ($line -notmatch '^\|\s*\[(.+?)\]\((.+?)\)\s*\|(.+)$') { continue }
        $title = $matches[1]
        $rel = $matches[2]
        $rest = @($matches[3] -split '\|')
        $ver = ''; $product = ''; $pages = ''
        if ($rest.Count -ge 1) { $ver = $rest[0].Trim() }
        if ($rest.Count -ge 2) { $product = $rest[1].Trim() }
        if ($rest.Count -ge 3) { $pages = $rest[2].Trim() }
        $books += [pscustomobject]@{
            Title = $title; Rel = $rel; Version = $ver; Product = $product; Pages = $pages
            Folder = ''; Md = ''; RelMd = ''
        }
    }
    if ($books.Count -eq 0) { return $null }

    # Resolve each book's folder and its concatenated markdown file once. INDEX.md's own
    # links point at a "...Name" folder that does not exist, so folders are matched by their
    # unique "<NNN>_" prefix (falling back to the exact name).
    $byFolder = @{}
    $byPrefix = @{}
    foreach ($d in (Get-ChildItem -LiteralPath $base -Directory -ErrorAction SilentlyContinue)) {
        $byFolder[$d.Name] = $d.FullName
        if ($d.Name -match '^(\d+)_') { $byPrefix[$matches[1]] = $d.FullName }
    }
    foreach ($b in $books) {
        $relFolder = $b.Rel -replace '/', '\'
        $slash = $relFolder.LastIndexOf('\')
        if ($slash -gt 0) { $relFolder = $relFolder.Substring(0, $slash) }
        $dir = $byFolder[$relFolder]
        if (-not $dir -and $relFolder -match '^(\d+)_') { $dir = $byPrefix[$matches[1]] }
        if (-not $dir) { continue }
        $b.Folder = $dir
        $md = Get-ChildItem -LiteralPath $dir -Filter '*_full.md' -ErrorAction SilentlyContinue | Select-Object -First 1
        if ($md) {
            $b.Md = $md.FullName
            try { $b.RelMd = $md.FullName.Substring($root.Length).TrimStart('\') } catch { $b.RelMd = $md.Name }
        }
    }

    $stamp = ''
    try { $stamp = (Get-Item -LiteralPath $index).LastWriteTimeUtc.Ticks.ToString() } catch { }
    $cacheFile = Get-DocsCacheFile $root $index

    $pages = New-Object 'System.Collections.Generic.List[object]'
    $loaded = Read-DocsPageCache $cacheFile $root $stamp $books $pages
    # A cache that yields nothing is worse than no cache (an interrupted build can leave one).
    if ($loaded -and $pages.Count -eq 0) { $loaded = $false }

    if (-not $loaded) {
        $swTotal = [Diagnostics.Stopwatch]::StartNew()
        for ($i = 0; $i -lt $books.Count; $i++) {
            $dir = $books[$i].Folder
            if (-not $dir) { continue }
            $csv = Join-Path $dir 'index.csv'
            if (-not (Test-Path -LiteralPath $csv)) { continue }
            try {
                foreach ($row in (Import-Csv -LiteralPath $csv)) {
                    if (-not $row.Title) { continue }
                    $pages.Add([pscustomobject]@{
                        Book = $i; Order = [string]$row.Order; Title = [string]$row.Title
                        Depth = [string]$row.Depth; Kb = [string]$row.KB
                    })
                }
            } catch { }
        }
        $swTotal.Stop()
        Write-Log 'INFO' ("docs: built page catalog, {0} pages from {1} books in {2}s" -f $pages.Count, $books.Count, [Math]::Round($swTotal.Elapsed.TotalSeconds, 1))
        Write-DocsPageCache $cacheFile $root $stamp $pages
    }

    $script:docsCatalog = [pscustomobject]@{ Root = $root; Index = $index; Books = $books; Pages = $pages }
    Write-Log 'INFO' "docs: catalog ready, $($books.Count) books / $($pages.Count) pages from $root"
    return $script:docsCatalog
}

function Get-SearchTokens([string]$q) {
    return @(($q.ToLowerInvariant() -split '[^a-z0-9_]+') | Where-Object { $_.Length -ge 2 } | Select-Object -Unique)
}

function Format-DocsHit($cat, $page, $book, [int]$rank) {
    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("$rank. $($page.Title)")
    [void]$sb.AppendLine("   book: $($book.Title)   [$($book.Product), $($book.Version)]   page $($page.Order) of $($book.Pages)")
    [void]$sb.AppendLine("   read: path=`"$($book.RelMd)`" page=$($page.Order)")
    return $sb.ToString()
}

# Ranks page titles first (that is where the real subjects live: "TOF: Start off-delay
# timer"), then falls back to book titles. mode=fulltext greps inside the best books and,
# unlike a title search, keeps scanning other books until it finds hits or runs out of budget.
function Invoke-DocsSearch([string]$query, [int]$limit, [string]$mode, [string]$version, [int]$maxBooks) {
    $cat = Get-DocsCatalog
    if (-not $cat) {
        return "No documentation corpus is configured. Set -DocsRoot (or the TIA_DOCS_ROOT environment variable) to a folder that contains INDEX.md, build one with scripts\siemens-docs\ (default <repo>\tia_docs_full), or drop the corpus in '$($script:workspaceRoot)\tia_docs_full'."
    }
    $tokens = Get-SearchTokens $query
    if ($tokens.Count -eq 0) { return "Query '$query' is too short to search." }
    if ($maxBooks -lt 1) { $maxBooks = 80 }

    $allowed = New-Object 'System.Collections.Generic.HashSet[int]'
    $bookScore = @{}
    for ($i = 0; $i -lt $cat.Books.Count; $i++) {
        $b = $cat.Books[$i]
        if ($version -and $b.Version -ne $version) { continue }
        [void]$allowed.Add($i)
        $t = $b.Title.ToLowerInvariant()
        $pr = $b.Product.ToLowerInvariant()
        $s = 0
        foreach ($tok in $tokens) {
            if ($t.Contains($tok)) { $s += 3 }
            if ($pr.Contains($tok)) { $s += 1 }
        }
        if ($s -gt 0) { $bookScore[$i] = $s }
    }
    if ($allowed.Count -eq 0) { return "No book in the corpus matches version '$version'." }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("Documentation search: '$query' (mode: $mode$(if ($version) { ", $version" }))")
    [void]$sb.AppendLine("Corpus: $($cat.Root) - $($cat.Books.Count) books, $($cat.Pages.Count) pages indexed")

    if ($mode -eq 'fulltext') {
        # Best books first: title-ranked, then books whose page titles matched, then the rest.
        $pageBookScore = @{}
        $pageHits = New-Object 'System.Collections.Generic.List[object]'
        foreach ($p in $cat.Pages) {
            if (-not $allowed.Contains($p.Book)) { continue }
            $t = $p.Title.ToLowerInvariant()
            $s = 0
            foreach ($tok in $tokens) { if ($t.Contains($tok)) { $s += 6 } }
            if ($s -eq 0) { continue }
            $pageHits.Add([pscustomobject]@{ Page = $p; Score = $s })
            if ($s -gt 4) { $pageBookScore[$p.Book] = 1 }
        }

        $order = New-Object 'System.Collections.Generic.List[int]'
        foreach ($i in @($bookScore.Keys | Sort-Object { $bookScore[$_] } -Descending)) { $order.Add([int]$i) }
        foreach ($i in @($pageBookScore.Keys | Sort-Object)) { if (-not $bookScore.ContainsKey($i)) { $order.Add([int]$i) } }
        for ($i = 0; $i -lt $cat.Books.Count; $i++) {
            if ($allowed.Contains($i) -and -not $bookScore.ContainsKey($i) -and -not $pageBookScore.ContainsKey($i)) { $order.Add($i) }
        }

        $deadline = [Environment]::TickCount + 60000
        $hits = 0
        $scanned = 0
        $scannedBooks = New-Object 'System.Collections.Generic.List[string]'
        foreach ($i in $order) {
            if ($hits -ge $limit -or $scanned -ge $maxBooks -or [Environment]::TickCount -gt $deadline) { break }
            $b = $cat.Books[$i]
            if ([string]::IsNullOrWhiteSpace($b.Md) -or -not (Test-Path -LiteralPath $b.Md)) { continue }
            $scanned++
            $scannedBooks.Add($b.Title)
            $pageNo = ''; $pageTitle = ''
            $sr = $null
            $lineNo = 0
            $bookHits = 0
            try {
                $sr = New-Object System.IO.StreamReader($b.Md, [System.Text.Encoding]::UTF8)
                $line = $null
                while ($null -ne ($line = $sr.ReadLine())) {
                    $lineNo++
                    if ($line -match '^#\s+(\d+)\.\s+(.*)$') {
                        $pageNo = $matches[1]; $pageTitle = $matches[2].Trim(); continue
                    }
                    # The corpus inlines screenshots as base64 data URIs; those lines match
                    # almost any query and are useless as search results.
                    if ($line.Length -gt 4000) { continue }
                    if ($line.IndexOf('data:image/', [StringComparison]::OrdinalIgnoreCase) -ge 0) { continue }
                    if ($line.IndexOf($query, [StringComparison]::OrdinalIgnoreCase) -lt 0) { continue }
                    $txt = ($line -replace '\s+', ' ').Trim()
                    if ($txt.Length -gt 300) { $txt = $txt.Substring(0, 300) + '...' }
                    if ($bookHits -eq 0) {
                        [void]$sb.AppendLine('')
                        [void]$sb.AppendLine("== $($b.Title)   [$($b.Product), $($b.Version)]")
                        [void]$sb.AppendLine("   read: path=`"$($b.RelMd)`" page=$pageNo")
                    }
                    [void]$sb.AppendLine("   L$lineNo  (page $pageNo - $pageTitle)")
                    [void]$sb.AppendLine("     $txt")
                    $bookHits++
                    $hits++
                    if ($hits -ge $limit) { break }
                }
            } catch {
                Write-Log 'WARN' "docs: fulltext scan failed on '$($b.Md)': $($_.Exception.Message)"
            } finally {
                if ($sr) { $sr.Dispose() }
            }
        }

        if ($hits -eq 0) {
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine("No literal match for '$query' in $scanned book(s) scanned.")
            [void]$sb.AppendLine("Scanned: " + (($scannedBooks | Select-Object -First 12) -join '; ') + $(if ($scannedBooks.Count -gt 12) { ' ...' } else { '' }))
            [void]$sb.AppendLine('Try mode=titles with fewer words, or a shorter query string.')
        } else {
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine("$hits hit(s) in $scanned book(s) scanned.")
        }
        return $sb.ToString()
    }

    $pageHits = New-Object 'System.Collections.Generic.List[object]'
    foreach ($p in $cat.Pages) {
        if (-not $allowed.Contains($p.Book)) { continue }
        $t = $p.Title.ToLowerInvariant()
        $s = 0
        $matched = 0
        foreach ($tok in $tokens) { if ($t.Contains($tok)) { $s += 6; $matched++ } }
        if ($s -eq 0) { continue }
        # A page that contains every query word is much more likely to be the subject.
        if ($matched -eq $tokens.Count) { $s += 12 }
        if ($bookScore.ContainsKey($p.Book)) { $s += $bookScore[$p.Book] }
        $pageHits.Add([pscustomobject]@{ Page = $p; Score = $s })
    }

    if ($pageHits.Count -gt 0) {
        $ranked = @($pageHits | Sort-Object Score -Descending | Select-Object -First $limit)
        [void]$sb.AppendLine("Page matches: $($pageHits.Count)")
        [void]$sb.AppendLine('')
        $n = 1
        foreach ($h in $ranked) {
            [void]$sb.Append($(Format-DocsHit $cat $h.Page $cat.Books[$h.Page.Book] $n))
            $n++
        }
        [void]$sb.AppendLine('Use tia_portal_docs_read with the read hint, or mode=fulltext to search inside the books.')
        return $sb.ToString()
    }

    if ($bookScore.Count -gt 0) {
        $ranked = @($bookScore.Keys | Sort-Object { $bookScore[$_] } -Descending | Select-Object -First $limit)
        [void]$sb.AppendLine("No page title matched; book matches: $($bookScore.Count)")
        [void]$sb.AppendLine('')
        $n = 1
        foreach ($i in $ranked) {
            $b = $cat.Books[$i]
            [void]$sb.AppendLine("$n. $($b.Title)")
            [void]$sb.AppendLine("   product: $($b.Product)   version: $($b.Version)   pages: $($b.Pages)   score: $($bookScore[$i])")
            [void]$sb.AppendLine("   read: path=`"$($b.RelMd)`"")
            $n++
        }
        return $sb.ToString()
    }

    [void]$sb.AppendLine('')
    [void]$sb.AppendLine('No page title or book title matched. Try fewer, more general words, or mode=fulltext.')
    return $sb.ToString()
}

function Resolve-DocsBook($cat, [string]$path) {
    $candidate = $path
    if (-not [System.IO.Path]::IsPathRooted($candidate)) { $candidate = Join-Path $cat.Root $candidate }
    $full = $null
    try { $full = [System.IO.Path]::GetFullPath($candidate) } catch { $full = $null }

    if ($full -and $full.StartsWith($cat.Root, [System.StringComparison]::OrdinalIgnoreCase) -and (Test-Path -LiteralPath $full)) {
        $hit = @($cat.Books | Where-Object { $_.Md -eq $full } | Select-Object -First 1)
        if ($hit.Count -gt 0) { return $hit[0] }
        return [pscustomobject]@{ Title = (Split-Path -Leaf $full); Md = $full; RelMd = $full.Substring($cat.Root.Length).TrimStart('\'); Product = ''; Version = ''; Pages = '' }
    }

    # Convenience: accept part of a book title or of the file path.
    $byTitle = @($cat.Books | Where-Object { $_.Title -like "*$path*" -or $_.RelMd -like "*$path*" } | Select-Object -First 1)
    if ($byTitle.Count -gt 0) { return $byTitle[0] }
    return $null
}

# Reads a line range, or one page of a book when -page is given. Page boundaries are the
# "# <order>. <title>" headings the downloader writes between pages.
function Invoke-DocsRead([string]$relPath, [string]$page, [int]$offset, [int]$limit) {
    $cat = Get-DocsCatalog
    if (-not $cat) {
        return "No documentation corpus is configured. Set -DocsRoot (or TIA_DOCS_ROOT) to a folder containing INDEX.md, or build one with scripts\siemens-docs\."
    }
    if ([string]::IsNullOrWhiteSpace($relPath)) { return 'path is required.' }

    $book = Resolve-DocsBook $cat $relPath
    if (-not $book) { return "No book in the corpus matches '$relPath'. Use tia_portal_docs_search to find one." }
    if ([string]::IsNullOrWhiteSpace($book.Md) -or -not (Test-Path -LiteralPath $book.Md)) {
        return "The book '$($book.Title)' has no readable markdown file in the corpus."
    }
    if ($offset -lt 1) { $offset = 1 }
    if ($limit -lt 1) { $limit = 200 }
    if ($limit -gt 500) { $limit = 500 }

    $sb = New-Object System.Text.StringBuilder
    $sr = $null
    try {
        $sr = New-Object System.IO.StreamReader($book.Md, [System.Text.Encoding]::UTF8)
        $lineNo = 0
        $emitted = 0

        if ([string]::IsNullOrWhiteSpace($page)) {
            # Line-range mode: just return offset..offset+limit-1.
            while ($null -ne ($line = $sr.ReadLine())) {
                $lineNo++
                if ($lineNo -lt $offset) { continue }
                if ($emitted -ge $limit) { break }
                [void]$sb.AppendLine(("{0}: {1}" -f $lineNo, $line))
                $emitted++
            }
            if ($emitted -eq 0) { return "'$($book.Title)' has no content at line $offset." }
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine("($emitted line(s) from line $offset of $($book.Md))")
            return $sb.ToString()
        }

        # Page mode: find the page heading, then return its body up to the next page.
        $inPage = $false
        $pageLabel = ''
        while ($null -ne ($line = $sr.ReadLine())) {
            $lineNo++
            if ($line -match '^#\s+(\d+)\.\s+(.*)$') {
                $order = $matches[1]; $title = $matches[2].Trim()
                if ($inPage) { break }
                $wantOrder = $page -match '^\d+$' -and $order -eq $page
                $wantTitle = -not ($page -match '^\d+$') -and $title.ToLowerInvariant().Contains($page.ToLowerInvariant())
                if ($wantOrder -or $wantTitle) {
                    $inPage = $true
                    $pageLabel = "page $order - $title"
                    [void]$sb.AppendLine("$($book.Md) :: $pageLabel")
                    [void]$sb.AppendLine('')
                }
                continue
            }
            if (-not $inPage) { continue }
            if ($emitted -ge $limit) { break }
            [void]$sb.AppendLine($line)
            $emitted++
        }

        if (-not $inPage) {
            return "Page '$page' was not found in '$($book.Title)'. Use tia_portal_docs_search to list its pages."
        }
        if ($emitted -eq 0) { return "Page '$page' in '$($book.Title)' has no content." }
        if ($emitted -ge $limit) {
            [void]$sb.AppendLine('')
            [void]$sb.AppendLine("(truncated at $limit lines - raise limit, or read the book by offset)")
        }
        return $sb.ToString()
    } catch {
        return "Could not read $($book.Md) : $($_.Exception.Message)"
    } finally {
        if ($sr) { $sr.Dispose() }
    }
}

Register-Tool 'tia_portal_docs_search' 'Search the local offline TIA Portal documentation corpus (662 books, ~91k pages). mode=titles matches page and book titles; mode=fulltext greps inside the books, best candidates first. Optional version filter, e.g. v21. Needs -DocsRoot or TIA_DOCS_ROOT.' @{
    type = 'object'
    properties = @{
        query = @{ type = 'string'; description = 'Words to look for, e.g. "TOF off-delay" or "WinCC Unified scripting".' }
        mode = @{ type = 'string'; enum = @('titles', 'fulltext'); description = 'titles (default) or fulltext.' }
        limit = @{ type = 'integer'; description = 'Maximum results (default 10, max 50).' }
        version = @{ type = 'string'; description = 'Optional book version filter, e.g. v21 (the corpus also carries v19 and v20).' }
        maxBooks = @{ type = 'integer'; description = 'fulltext only: how many books to scan before giving up (default 80).' }
    }
    required = @('query')
} {
    param($envCtx, $toolArgs)
    $mode = 'titles'
    if ($toolArgs.mode) { $mode = [string]$toolArgs.mode }
    $limit = 10
    if ($toolArgs.limit) { $limit = [int]$toolArgs.limit }
    if ($limit -lt 1) { $limit = 10 }
    if ($limit -gt 50) { $limit = 50 }
    $maxBooks = 80
    if ($toolArgs.maxBooks) { $maxBooks = [int]$toolArgs.maxBooks }
    return (Invoke-DocsSearch ([string]$toolArgs.query) $limit $mode ([string]$toolArgs.version) $maxBooks)
} $null 'none'

Register-Tool 'tia_portal_docs_read' 'Read part of one book from the offline TIA Portal documentation corpus. Pass the "read: path=..." hint from docs_search. With page=<order or title fragment> it returns just that page; without it, it returns a line range starting at offset.' @{
    type = 'object'
    properties = @{
        path = @{ type = 'string'; description = 'Book file path (relative to the corpus) or a distinctive part of a book title.' }
        page = @{ type = 'string'; description = 'Optional page: its order number or part of its title.' }
        offset = @{ type = 'integer'; description = 'First line to return when no page is given (1-based, default 1).' }
        limit = @{ type = 'integer'; description = 'How many lines to return (default 200, max 500).' }
    }
    required = @('path')
} {
    param($envCtx, $toolArgs)
    $offset = 1
    if ($toolArgs.offset) { $offset = [int]$toolArgs.offset }
    $limit = 200
    if ($toolArgs.limit) { $limit = [int]$toolArgs.limit }
    $page = ''
    if ($toolArgs.page) { $page = [string]$toolArgs.page }
    return (Invoke-DocsRead ([string]$toolArgs.path) $page $offset $limit)
} $null 'none'
Write-Log 'INFO' "TIA Portal MCP server ready (access-mode: $(if ($script:readOnly) { 'read-only' } else { 'read-write' }))"

# Dialog handling is started lazily by Connect-Project: the Confirmation handler right
# after Attach(), the legacy UIA watcher (opt-in) right before it. Keeping both out of
# server startup keeps the process' initial behaviour minimal.

# ---- JSON-RPC request loop ----
function Handle-Request($msg) {
    $id = $msg.id
    $method = $msg.method
    $params = $msg.params

    # JSON-RPC notifications carry no id and must never get a response.
    if ($method -eq 'exit') { $script:running = $false; return }
    if ($null -eq $id) { return }

    switch ($method) {
        'initialize' {
            Send-Response $id @{
                protocolVersion = '2024-11-05'
                capabilities = @{ tools = @{ listChanged = $false } }
                serverInfo = @{ name = 'tia-portal-mcp-server'; version = $script:serverVersion }
            }
        }
        'initialized' { # notification, no response
        }
        'notifications/initialized' { # notification, no response
        }
        'tools/list' {
            Ensure-TiaMcpTools
            $list = @()
            foreach ($kv in $script:tools.GetEnumerator()) {
                $t = $kv.Value
                $list += @{ name = $kv.Key; description = $t.description; inputSchema = $t.inputSchema }
            }
            Send-Response $id @{ tools = $list }
        }
        'tools/call' {
            $name = $params.name
            $toolArgs = if ($null -ne $params.arguments) { $params.arguments } else { @{} }
            # The upstream tools are merged lazily; make sure they exist even when a
            # client calls a tool before it has asked for the tool list.
            Ensure-TiaMcpTools
            if (-not $script:tools.ContainsKey($name)) {
                Send-Error $id -32601 "Unknown tool: $name"
                return
            }
            try {
                $tool = $script:tools[$name]
                # PLC/ HMI tools need the Openness assemblies; fail with a useful message on a
                # machine where TIA Portal is not installed (the upstream tools still work).
                if (-not $tool.upstream -and -not $script:opennessReady -and $tool.context -ne 'none' -and $name -ne 'tia_portal_plc_sim') {
                    Send-Error $id -32603 ("TIA Portal Openness is not available on this machine. " +
                        "Install TIA Portal, or set TIA_OPENNESS_API_DIR to the folder containing " +
                        "Siemens.Engineering.Base.dll (…\Portal V*\PublicAPI\V*\net48).")
                    return
                }
                # Guardrail 1: read-only mode refuses anything that mutates.
                # Guardrail 2: the first project mutation of the session takes a backup,
                #               and is refused if that backup cannot be taken.
                $mutation = Test-MutationKind $name $toolArgs
                if ($null -ne $mutation) {
                    if ($script:readOnly) {
                        Write-Log 'WARN' "blocked in read-only mode: $name"
                        $what = if ($mutation -eq 'machine') { 'the PLC or simulator' } else { 'the project' }
                        Send-Error $id -32603 ("'$name' changes $what, but this server is running in read-only mode. " +
                            "Restart it with -AccessMode read-write to allow changes.")
                        return
                    }
                    if ($mutation -eq 'project') {
                        $bk = Invoke-PreMutationBackup
                        if (-not $bk.ok) {
                            Write-Log 'ERROR' "backup refused mutation: $name"
                            Send-Error $id -32603 $bk.error
                            return
                        }
                    }
                }
                if ($tool.upstream) {
                    if ($tool.upstream -ne 'get_project_status') {
                        $gate = Test-UpstreamAccess $tool.upstream $toolArgs
                        if ($null -ne $gate) { Send-Error $id -32603 $gate; return }
                    }
                    $result = Invoke-UpstreamTool $tool.upstream $toolArgs
                } else {
                    $ctx = switch ($tool.context) {
                        'project' { Connect-Project }
                        'none'    { $null }
                        default   { Connect-Hmi }
                    }
                    try { $result = & $tool.handler $ctx $toolArgs $name }
                    finally { } # leave GUI instance open
                }
                try {
                    $isVciWrite = ($name -eq 'tia_portal_vci' -and @('workspaces','mappings') -notcontains [string](Get-ArgValue $toolArgs 'operation'))
                    $succeeded = $false
                    if ($result -is [hashtable]) { $succeeded = [bool]$result.success }
                    elseif ($result -is [string] -and $result -match '"success"\s*:\s*true') { $succeeded = $true }
                    if (($isVciWrite -or (Test-MutationKind $name $toolArgs)) -and $succeeded) {
                        Write-ActionJournal $name $toolArgs
                    }
                } catch { }                if ($result -is [hashtable] -and $result.ContainsKey('success')) {
                    if ($result.success) { Send-Response $id $result.result }
                    else { Send-Error $id -32603 $result.error }
                } else {
                    $text = ''
                    if ($null -ne $result) {
                        if ($result -is [array]) { $text = (($result | ForEach-Object { [string]$_ }) -join "`n") }
                        else { $text = [string]$result }
                    }
                    Send-Response $id @{ content = @(@{ type = 'text'; text = $text }) }
                }
            } catch {
                Send-Error $id -32603 ($_.Exception.Message)
            }
        }
        'shutdown' { Send-Response $id $null; $script:running = $false }
        'exit' { $script:running = $false }
        default { Send-Error $id -32601 "Unknown method: $method" }
    }
}

$script:running = $true
Write-DebugLog "TRACE: entering request loop"
while ($script:running) {
    $line = $stdinReader.ReadLine()
    if ($null -eq $line) { break }
    Write-DebugLog ("TRACE: recv " + $line.Length + " chars")
    if ([string]::IsNullOrWhiteSpace($line)) { continue }
    try { $msg = $line | ConvertFrom-Json } catch { continue }
    Handle-Request $msg
}

Stop-ConfirmationHandler
Stop-TiaMcp
Stop-OpennessApprover
Write-Log 'INFO' 'TIA Portal MCP server stopped'

