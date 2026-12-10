<#
  Download every catalog book page-by-page as HTML (resumable; entitlement-locked books skipped).
  Part of the tia-portal-mcp-wrapper repository (scripts/siemens-docs/).
  Builds/refreshes a LOCAL offline copy of the Siemens TIA Portal
  Information System (docs.tia.siemens.cloud) under <repo>\tia_docs_full
  (gitignored - Siemens documentation is copyrighted by Siemens AG and is
  NOT redistributed by this repository; build your copy locally with your
  own access). Point -CorpusRoot elsewhere if needed, then start the MCP
  server with -DocsRoot <corpus> (or env TIA_DOCS_ROOT).
#>
param([string]$CorpusRoot = '')
$script:repoRoot = Split-Path -Parent (Split-Path -Parent $PSScriptRoot)
if ([string]::IsNullOrWhiteSpace($CorpusRoot)) { $CorpusRoot = Join-Path $script:repoRoot 'tia_docs_full' }

$ErrorActionPreference = 'Continue'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]'Tls13, Tls12, Tls11, Tls'
$base = 'https://docs.tia.siemens.cloud'
$outDir = Join-Path $CorpusRoot 'en-US'
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$catalogPath = Join-Path $CorpusRoot 'catalog_enus.csv'
$catalog = Import-Csv $catalogPath
$catalog = $catalog | Where-Object { $_.mapId } | Sort-Object @{Expression = { $_.version }; Descending = $true }, title

# locked (entitlement 401/403) books: skip early, they always fail TOC
$lockedPath = Join-Path $CorpusRoot 'restricted_books.csv'
$locked = @()
if (Test-Path $lockedPath) { $locked = @(Import-Csv $lockedPath | ForEach-Object { [string]$_.mapId }) }
"locked books to skip: $($locked.Count)" | Out-Host

# ---- timeout-safe HTTP fetch (PS 5.1 Invoke-WebRequest can hang forever on stalled body reads) ----
function Get-HttpContent([string]$url, [int]$timeoutMs = 45000) {
    $resp = $null
    try {
        $req = [System.Net.HttpWebRequest]::Create($url)
        $req.Method = 'GET'
        $req.Timeout = $timeoutMs
        $req.ReadWriteTimeout = $timeoutMs
        $req.Proxy = $null
        $req.UserAgent = 'Mozilla/5.0 (Windows NT 10.0; Win64; x64)'
        $resp = $req.GetResponse()
        $stream = $resp.GetResponseStream()
        $sr = New-Object System.IO.StreamReader($stream, [System.Text.Encoding]::UTF8)
        $content = $sr.ReadToEnd()
        $sr.Close(); $stream.Close(); $resp.Close()
        return $content
    } catch {
        try { if ($resp -ne $null) { $resp.Close() } } catch { }
        return $null
    }
}

function Get-JsonPages([string]$url) {
    for ($t = 1; $t -le 3; $t++) {
        $c = Get-HttpContent $url 30000
        if ($c) {
            try { return ($c | ConvertFrom-Json) } catch { }
        }
        Start-Sleep -Seconds (2 * $t)
    }
    return $null
}

$n = 0; $failBooks = 0; $skipBooks = 0
foreach ($row in $catalog) {
    $n++
    if ($locked -contains [string]$row.mapId) { "[$n] LOCKED (entitlement): $($row.title)" | Out-Host; $skipBooks++; continue }
    $safe = ($row.title -replace '[\\/:*?"<>|~]', ' ' -replace '\s+', ' ').Trim()
    if ($safe.Length -gt 40) { $safe = $safe.Substring(0, 40).Trim() }
    $v = ($row.version -replace '\D', '')
    $folder = Join-Path $outDir ('{0:D3}_v{1}_{2}' -f $n, $v, $safe)
    $flag = Join-Path $folder '_download_complete.flag'
    if (Test-Path $flag) { $skipBooks++; continue }
    try {
        if (-not (Test-Path $folder)) { New-Item -ItemType Directory -Path $folder -Force | Out-Null }
        if (-not (Test-Path (Join-Path $folder 'html'))) { New-Item -ItemType Directory -Path (Join-Path $folder 'html') -Force | Out-Null }
        $htmlDir = Join-Path $folder 'html'

        # ---- TOC ----
        $p = Get-JsonPages "$base/api/khub/maps/$($row.mapId)/pages"
        if ($null -eq $p) { "[$n] TOC FAILED: $($row.mapId)" | Out-Host; $failBooks++; continue }

        $nodes = New-Object System.Collections.Generic.List[object]
        $seenToc = @{}
        function Walk-Toc2($list, [int]$depth) {
            foreach ($nn in $list) {
                if ($null -eq $nn) { continue }
                $tid = [string]$nn.tocId
                if ([string]::IsNullOrEmpty($tid)) { continue }
                if ($script:seenToc.ContainsKey($tid)) { continue }
                $script:seenToc[$tid] = $true
                $script:nodes.Add([pscustomobject]@{ contentId = [string]$nn.contentId; title = [string]$nn.title; prettyUrl = [string]$nn.prettyUrl; depth = $depth })
                Walk-Toc2 (@($nn.pageToc) + @($nn.children)) ($depth + 1)
            }
        }
        $pt = $p.paginatedToc
        $root = @()
        if ($pt -is [array]) { $root = $pt }
        elseif ($pt -ne $null -and $pt.PSObject.Properties['0']) { $root = @($pt.'0') }
        elseif ($pt -ne $null) { $root = @($pt) }
        Walk-Toc2 $root 0

        # ---- download topics ----
        $index = New-Object System.Collections.Generic.List[object]
        $k = 0; $failed = 0
        foreach ($node in $nodes) {
            $k++
            $safeT = ($node.title -replace '[\\/:*?"<>|~]', ' ' -replace '\s+', '_').Trim()
            if (-not $safeT) { $safeT = 'untitled' }
            if ($safeT.Length -gt 50) { $safeT = $safeT.Substring(0, 50).Trim() }
            $file = Join-Path $htmlDir ("{0:D3}_{1}.html" -f $k, $safeT)
            # per-page resume: keep already-downloaded pages; only fetch missing ones
            if ((Test-Path $file) -and ((Get-Item $file).Length -gt 200)) {
                $kb = [int]((Get-Item $file).Length / 1KB)
                $index.Add([pscustomobject]@{ Order = $k; Title = $node.title; Depth = $node.depth; File = (Split-Path $file -Leaf); KB = $kb; Status = 'ok'; PrettyUrl = $node.prettyUrl })
                continue
            }
            $url = "$base/api/khub/maps/$($row.mapId)/topics/$($node.contentId)/content"
            $okNow = $false
            for ($try = 1; $try -le 2; $try++) {
                $c = Get-HttpContent $url 60000
                if ($c) {
                    [System.IO.File]::WriteAllText($file, $c, (New-Object System.Text.UTF8Encoding($false)))
                    $okNow = $true
                    break
                }
                Start-Sleep -Seconds (1 + $try)
            }
            if (-not $okNow) { $failed++ }
            $kb = 0
            if ($okNow -and (Test-Path $file)) { $kb = [int]((Get-Item $file).Length / 1KB) }
            $index.Add([pscustomobject]@{ Order = $k; Title = $node.title; Depth = $node.depth; File = (Split-Path $file -Leaf); KB = $kb; Status = $(if ($okNow) { 'ok' } else { 'failed' }); PrettyUrl = $node.prettyUrl })
            Start-Sleep -Milliseconds 60
        }

        $meta = [pscustomobject]@{
            mapId = $row.mapId; title = $row.title; version = $row.version; product = $row.product
            platform = $row.platform; swVersion = $row.swVersion; wordCount = $row.wordCount
            readerUrl = $row.readerUrl; pages = $k; failed = $failed; downloaded = [DateTime]::Now.ToString('yyyy-MM-dd HH:mm')
        }
        $meta | Select-Object title, version, product, platform, swVersion, wordCount, mapId, readerUrl, pages, failed, downloaded | Export-Csv -Path (Join-Path $folder '_book_meta.csv') -NoTypeInformation -Encoding UTF8
        $index | Export-Csv -Path (Join-Path $folder 'index.csv') -NoTypeInformation -Encoding UTF8
        if ($failed -eq 0) { Set-Content -Path $flag -Value '' } else { $failBooks++ }
        "[$n/$($catalog.Count)] $($row.title) -- $k pages, failed $failed" | Out-Host
    } catch {
        "[$n] CRASH on $($row.title): $($_.Exception.Message)" | Out-Host
        $failBooks++
    }
    Start-Sleep -Milliseconds 80
}
"FINISHED: total=$($catalog.Count) skipped=$skipBooks booksWithIssues=$failBooks" | Out-Host
