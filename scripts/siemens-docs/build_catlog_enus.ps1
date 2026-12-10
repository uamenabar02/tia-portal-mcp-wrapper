<#
  Enumerate the en-US book catalog from the Siemens sitemap (catalog_enus.csv).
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

$ErrorActionPreference = 'Stop'
[Net.ServicePointManager]::SecurityProtocol = [Net.SecurityProtocolType]'Tls13, Tls12, Tls11, Tls'
$base = 'https://docs.tia.siemens.cloud'
$outDir = $CorpusRoot
if (-not (Test-Path $outDir)) { New-Item -ItemType Directory -Path $outDir -Force | Out-Null }
$lsPath = Join-Path $outDir 'catalog_enus.csv'
$logPath = Join-Path $outDir 'catalog_enus.log'
Start-Transcript -Path $logPath -Append | Out-Null

try {
    $s = Invoke-WebRequest -Uri "$base/sitemap/structured/1.xml" -UseBasicParsing -Proxy $null -TimeoutSec 60
    $urls = [regex]::Matches($s.Content, '<loc>(https://docs\.tia\.siemens\.cloud/r/[^<]+)</loc>') | ForEach-Object { $_.Groups[1].Value }
    $enus = $urls | Where-Object { $_ -match '/r/en-us/' } | Sort-Object -Unique
    "sitemap total URLs: $($urls.Count) | en-us book URLs: $($enus.Count)"

    $rows = New-Object System.Collections.Generic.List[object]
    $i = 0
    foreach ($u in $enus) {
        $i++
        # extract prettyUrl path part after /r/
        $rel = $u -replace [regex]::Escape("$base/r/"), ''
        try {
            $body = @{ prettyUrl = $rel } | ConvertTo-Json
            $r = Invoke-WebRequest -Uri "$base/internal/api/webapp/pretty-url/reader" -Method POST -ContentType 'application/json' -Body $body -UseBasicParsing -Proxy $null -TimeoutSec 30
            $j = $r.Content | ConvertFrom-Json
            $mapId = $j.documentId
            $tocId = $j.tocId
        } catch {
            "resolve FAILED ($i): $rel -- $($_.Exception.Message)" | Out-Host
            $mapId = ''; $tocId = ''
        }
        $title = $rel -replace '^en-us/v\d+/', ''
        $ver = if ($rel -match '/(v\d+)/') { $Matches[1] } else { '' }
        $rows.Add([pscustomobject]@{
            relUrl   = $rel
            mapId    = $mapId
            tocId    = $tocId
            version  = $ver
            titleGuess = $title
            readerUrl = $u
        })
        if ($i % 50 -eq 0) { "resolved $i / $($enus.Count)" | Out-Host }
        Start-Sleep -Milliseconds 100
    }

    # enrich with map metadata (title exactly, product, state) for resolved maps
    $i = 0
    foreach ($row in $rows) {
        $i++
        if ([string]::IsNullOrEmpty($row.mapId)) { continue }
        try {
            $m = Invoke-RestMethod -Uri "$base/api/khub/maps/$($row.mapId)" -Proxy $null -TimeoutSec 30
            $md = @{}
            foreach ($item in $m.metadata) { $md[$item.key] = ($item.values -join '|') }
            $row | Add-Member -Force NoteProperty title $m.title
            $row | Add-Member -Force NoteProperty product $md['Product']
            $row | Add-Member -Force NoteProperty state $md['PublicationState']
            $row | Add-Member -Force NoteProperty swVersion $md['SoftwareVersion']
            $row | Add-Member -Force NoteProperty platform $md['platform']
            $row | Add-Member -Force NoteProperty wordCount $md['ft:wordCount']
        } catch {
            "map detail FAILED ($i): $($row.mapId)" | Out-Host
        }
        if ($i % 50 -eq 0) { "enriched $i / $($rows.Count)" | Out-Host }
        Start-Sleep -Milliseconds 50
    }

    $rows | Export-Csv -Path $lsPath -NoTypeInformation -Encoding UTF8
    "catalog rows: $($rows.Count) -> $lsPath"
    $rows | Group-Object version | ForEach-Object { "  version $($_.Name): $($_.Count)" }
    $ok = $rows | Where-Object { -not [string]::IsNullOrEmpty($_.mapId) }
    "resolved to mapId: $($ok.Count)"
}
finally { Stop-Transcript | Out-Null }
