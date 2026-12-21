# plcsim_bridge.ps1 - JSON-lines bridge to the PLCSIM Advanced Simulation Runtime API.
#
# Spawned by tools/s7/live_router.py (channel "plcsim"), never called by hand.
# It attaches to a RUNNING PLCSIM Advanced instance through the simulator's own
# .NET API (Siemens.Simatic.Simulation.Runtime), so it reads and writes the
# simulated PLC's tag memory directly - no TCP, no PUT/GET, no S7comm. It is
# simulator-only by nature: a real CPU has no Simulation Runtime.
#
# No UIAutomation, no desktop enumeration, no Add-Type / P/Invoke: only
# [Reflection.Assembly]::LoadFile of the Siemens-signed API assembly, the same
# pattern the MCP server uses for Openness.
#
# Protocol: one JSON object per line on stdin/stdout.
#   -> {"op":"read","tags":["DB_AdvancedInput.Enable", ...]}
#   <- {"ok":true,"values":{"DB_AdvancedInput.Enable":false,...},"missing":[]}
#   -> {"op":"write","tag":"DB_AdvancedInput.RawSetpoint","type":"real","value":42.5}
#   <- {"ok":true}
#   -> {"op":"state"}   <- {"ok":true,"instance":"PLC_1_WATCH_2","state":"Run","tags":1399,...}
#   -> {"op":"refresh"} / {"op":"quit"}
# The first stdout line is {"ok":true,"ready":true,...} or {"ok":false,"error":"..."}.
param(
    [string]$Instance = '',
    [string]$ApiVersion = '4.0',
    [string]$ApiRoot = ''
)

$ErrorActionPreference = 'Stop'
[Console]::InputEncoding = [System.Text.Encoding]::UTF8
[Console]::OutputEncoding = [System.Text.Encoding]::UTF8

function Send-Json($obj) {
    $line = $obj | ConvertTo-Json -Compress -Depth 8
    [Console]::Out.WriteLine($line)
    [Console]::Out.Flush()
}

function Fail-Start([string]$msg) {
    Send-Json @{ ok = $false; error = $msg }
    exit 1
}

# --- locate and load the API assembly (path documented in the API manual) ---
if (-not $ApiRoot) {
    $reg = 'HKLM:\SOFTWARE\WOW6432Node\Siemens\Shared Tools\PLCSIMADV_SimRT'
    try {
        $p = (Get-ItemProperty -Path $reg -ErrorAction Stop).Path
        if ($p) { $ApiRoot = Join-Path $p 'API' }
    } catch { }
}
if (-not $ApiRoot) {
    $ApiRoot = 'C:\Program Files (x86)\Common Files\Siemens\PLCSIMADV\API'
}
$arch = if ([Environment]::Is64BitProcess) { 'x64' } else { 'x86' }
$dll = Join-Path (Join-Path $ApiRoot $ApiVersion) "Siemens.Simatic.Simulation.Runtime.Api.$arch.dll"
if (-not (Test-Path -LiteralPath $dll)) {
    Fail-Start ("PLCSIM Advanced API $ApiVersion not found at $dll - install S7-PLCSIM Advanced, " +
                "or set plcsim.api_version / plcsim.api_root in live_channels.json")
}
try {
    [Reflection.Assembly]::LoadFile($dll) | Out-Null
} catch {
    Fail-Start "cannot load PLCSIM Advanced API ${ApiVersion}: $($_.Exception.GetBaseException().Message)"
}

function Get-SDataValue($sv) {
    $code = [int]$sv.Type
    switch ($code) {
        2  { return [bool]$sv.Bool }
        3  { return [int]$sv.Int8 }
        4  { return [int]$sv.Int16 }
        5  { return [int]$sv.Int32 }
        6  { return [int64]$sv.Int64 }
        7  { return [int]$sv.UInt8 }
        8  { return [int]$sv.UInt16 }
        9  { return [uint32]$sv.UInt32 }
        10 { return [uint64]$sv.UInt64 }
        11 { return [double]$sv.Float }
        12 { return [double]$sv.Double }
        13 { return [string]$sv.Char }
        14 { return [string]$sv.WChar }
        default { throw "unsupported tag type ($code) - structures/arrays are not readable as a whole" }
    }
}

function ConvertTo-Bool($value) {
    if ($value -is [bool]) { return $value }
    if ($value -is [string]) { return @('1', 'true', 'yes', 'on') -contains $value.ToLowerInvariant() }
    return [bool]$value
}

function Write-Tag([string]$tag, $value, [string]$kind) {
    $pt = 0
    if ($script:tagTypes.ContainsKey($tag)) { $pt = [int]$script:tagTypes[$tag] }
    if ($pt -eq 0 -or $pt -eq 1) {
        # tag list has no primitive type for it: fall back to the s7_config type
        switch ($kind.ToLowerInvariant()) {
            'bool'  { $pt = 2 }  'sint'  { $pt = 3 }  'int'   { $pt = 4 }
            'dint'  { $pt = 5 }  'lint'  { $pt = 6 }  'usint' { $pt = 7 }
            'byte'  { $pt = 7 }  'word'  { $pt = 8 }  'uint'  { $pt = 8 }
            'dword' { $pt = 9 }  'udint' { $pt = 9 }  'ulint' { $pt = 10 }
            'real'  { $pt = 11 } 'lreal' { $pt = 12 } 'char'  { $pt = 13 }
            'wchar' { $pt = 14 }
        }
    }
    switch ($pt) {
        2  { $script:inst.WriteBool($tag, (ConvertTo-Bool $value)) }
        3  { $script:inst.WriteInt8($tag, [sbyte][int]$value) }
        4  { $script:inst.WriteInt16($tag, [int16][int]$value) }
        5  { $script:inst.WriteInt32($tag, [int32][int64]$value) }
        6  { $script:inst.WriteInt64($tag, [int64][double]$value) }
        7  { $script:inst.WriteUInt8($tag, [byte][int]$value) }
        8  { $script:inst.WriteUInt16($tag, [uint16][int]$value) }
        9  { $script:inst.WriteUInt32($tag, [uint32][double]$value) }
        10 { $script:inst.WriteUInt64($tag, [uint64][double]$value) }
        11 { $script:inst.WriteFloat($tag, [single][double]$value) }
        12 { $script:inst.WriteDouble($tag, [double]$value) }
        13 { $script:inst.WriteChar($tag, [sbyte][int]$value) }
        14 { $script:inst.WriteWChar($tag, [char][int]$value) }
        default { throw "cannot write $tag - unsupported tag type ($pt)" }
    }
}

function Update-TagMap {
    $E = [Siemens.Simatic.Simulation.Runtime.ETagListDetails]
    $all = [Enum]::Parse($E, 'IOMCTDB')
    # second argument false = include tags that are not marked HMI-visible
    $script:inst.UpdateTagList($all, $false)
    $script:tagTypes = @{}
    foreach ($ti in @($script:inst.TagInfos)) {
        $script:tagTypes[[string]$ti.Name] = [int]$ti.PrimitiveDataType
    }
}

# --- attach to the running instance -------------------------------------------
try {
    $T = [Siemens.Simatic.Simulation.Runtime.SimulationRuntimeManager]
    $infos = @($T::RegisteredInstanceInfo)
    if ($Instance) {
        $script:inst = $T::CreateInterface($Instance)
    } elseif ($infos.Count -gt 0) {
        $script:inst = $T::CreateInterface([string]$infos[0].Name)
    } else {
        Fail-Start ('no PLCSIM Advanced instance runs in this Windows session - start the instance ' +
                    'in PLCSIM Advanced (virtual Ethernet adapter mode) or set plcsim.instance in live_channels.json')
    }
    if ($null -eq $script:inst) {
        Fail-Start "PLCSIM Advanced instance '$Instance' not found"
    }
    Update-TagMap
} catch {
    Fail-Start "PLCSIM Advanced API $ApiVersion could not attach: $($_.Exception.GetBaseException().Message)"
}

Send-Json @{
    ok = $true; ready = $true
    instance = [string]$script:inst.Name
    state = [string]$script:inst.OperatingState
    controller = [string]$script:inst.ControllerName
    tags = $script:tagTypes.Count
    api_version = $ApiVersion
}

# --- request loop --------------------------------------------------------------
while ($true) {
    $line = [Console]::In.ReadLine()
    if ($null -eq $line) { break }
    if (-not $line.Trim()) { continue }
    try {
        $req = $line | ConvertFrom-Json
        $op = [string]$req.op
        if ($op -eq 'quit') {
            Send-Json @{ ok = $true }
            break
        }
        elseif ($op -eq 'read') {
            $values = [ordered]@{}
            $missing = New-Object System.Collections.Generic.List[string]
            foreach ($t in @($req.tags)) {
                $tag = [string]$t
                try {
                    $values[$tag] = Get-SDataValue ($script:inst.Read($tag))
                } catch {
                    $missing.Add($tag)
                }
            }
            Send-Json @{ ok = $true; values = $values; missing = @($missing) }
        }
        elseif ($op -eq 'write') {
            Write-Tag -tag ([string]$req.tag) -value $req.value -kind ([string]$req.type)
            Send-Json @{ ok = $true }
        }
        elseif ($op -eq 'state') {
            Send-Json @{
                ok = $true
                instance = [string]$script:inst.Name
                state = [string]$script:inst.OperatingState
                controller = [string]$script:inst.ControllerName
                tags = $script:tagTypes.Count
                api_version = $ApiVersion
            }
        }
        elseif ($op -eq 'refresh') {
            Update-TagMap
            Send-Json @{ ok = $true; tags = $script:tagTypes.Count }
        }
        else {
            Send-Json @{ ok = $false; error = "unknown op '$op'" }
        }
    } catch {
        Send-Json @{ ok = $false; error = $_.Exception.GetBaseException().Message }
    }
}
