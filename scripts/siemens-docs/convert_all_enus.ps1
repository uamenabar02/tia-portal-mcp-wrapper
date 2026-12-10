<#
  Convert downloaded HTML books to searchable Markdown (*_full.md) and rebuild en-US\INDEX.md.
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
$rootDir = Join-Path $CorpusRoot 'en-US'

function Convert-HtmlToText([string]$html) {
    # pull out tables; splice manually (.MatchEvaluator closure cannot modify outer $tables in PS)
    $tables = $null
    $ms = [regex]::Matches($html, '<table\b.*?</table>', 'Singleline,IgnoreCase')
    if ($ms.Count -gt 0) {
        $tables = @($ms | ForEach-Object { $_.Value })
        for ($j = $ms.Count - 1; $j -ge 0; $j--) {
            $m = $ms[$j]
            $html = $html.Remove($m.Index, $m.Length).Insert($m.Index, "`n@@TABLE$j@@`n")
        }
    }
    $html = [regex]::Replace($html, '<script\b.*?</script>', '', 'Singleline,IgnoreCase')
    $html = [regex]::Replace($html, '<style\b.*?</style>', '', 'Singleline,IgnoreCase')
    $html = [regex]::Replace($html, '<!--.*?-->', '', 'Singleline')
    $html = [regex]::Replace($html, '<img[^>]*src="([^"]+)"[^>]*>', ' ![$1]($1) ', 'IgnoreCase')
    for ($lvl = 6; $lvl -ge 1; $lvl--) {
        $h = ''
        for ($x = 1; $x -le $lvl; $x++) { $h += '#' }
        $html = [regex]::Replace($html, "<h$lvl\b[^>]*>", "`n$h ", 'IgnoreCase')
        $html = [regex]::Replace($html, "</h$lvl>", "`n", 'IgnoreCase')
    }
    $html = [regex]::Replace($html, '<li\b[^>]*>', "`n- ", 'IgnoreCase')
    $html = [regex]::Replace($html, '<(br|/p|/div|/tr|/h[1-6]|/li|/ul|/ol|/table|/pre)\s*/?>', "`n", 'IgnoreCase')
    $html = [regex]::Replace($html, '<[^>]+>', '')
    $html = [System.Net.WebUtility]::HtmlDecode($html)
    $html = [regex]::Replace($html, '\r?\n\s*\r?\n\s*\r?\n+', "`n`n")
    for ($t = 0; $t -lt $tables.Count; $t++) {
        $html = $html.Replace("@@TABLE$t@@", "`n" + $tables[$t] + "`n")
    }
    return $html.Trim()
}

$folders = Get-ChildItem $rootDir -Directory | Where-Object { Test-Path (Join-Path $_.FullName 'index.csv') } | Sort-Object Name
$master = New-Object System.Text.StringBuilder
[void]$master.AppendLine('# TIA Portal Information System - en-US - complete offline copy')
[void]$master.AppendLine('')
[void]$master.AppendLine('Source: Siemens Documentation (docs.tia.siemens.cloud) via Fluid Topics REST API.')
[void]$master.AppendLine('Generated: ' + [DateTime]::Now.ToString('yyyy-MM-dd HH:mm'))
[void]$master.AppendLine('')
[void]$master.AppendLine('| Book | Version | Product | Pages | Online |')
[void]$master.AppendLine('|------|---------|---------|-------|--------|')

$done = 0
foreach ($f in $folders) {
    $done++
    $idx = Import-Csv (Join-Path $f.FullName 'index.csv')
    $metaCsv = Join-Path $f.FullName '_book_meta.csv'
    $meta = if (Test-Path $metaCsv) { Import-Csv $metaCsv | Select-Object -First 1 } else { $null }
    $title = if ($meta) { $meta.title } else { $f.Name }
    $ver = if ($meta) { $meta.version } else { '' }
    $prod = if ($meta) { $meta.product } else { '' }
    $rurl = if ($meta) { $meta.readerUrl } else { '' }
    $rows = @($idx | Where-Object { $_.Status -eq 'ok' })
    if ($rows.Count -eq 0) { continue }

    $sb = New-Object System.Text.StringBuilder
    [void]$sb.AppendLine("# $title")
    [void]$sb.AppendLine('')
    [void]$sb.AppendLine("Version: $ver | Product: $prod | Pages: $($rows.Count)")
    [void]$sb.AppendLine("Online: $rurl")
    [void]$sb.AppendLine('')
    foreach ($e in $idx) {
        $file = Join-Path $f.FullName ('html\' + $e.File)
        if ([string]::IsNullOrEmpty($e.File) -or -not (Test-Path $file)) { continue }
        $html = Get-Content $file -Raw
        $text = Convert-HtmlToText $html
        $ind = $e.Depth
        [void]$sb.AppendLine(('# ' + $e.Order + '. ' + ([string]$e.Title)).Trim())
        [void]$sb.AppendLine($text)
        [void]$sb.AppendLine('')
        [void]$sb.AppendLine('---')
        [void]$sb.AppendLine('')
    }
    $mdPath = Join-Path $f.FullName ($f.Name + '_full.md')
    Set-Content -Path $mdPath -Value $sb.ToString() -Encoding UTF8
    $t = ($title -replace '\|', '/' -replace '\[', '' -replace '\]', '')
    [void]$master.AppendLine("| [$title]($f.Name/$($f.Name)_full.md) | $ver | $prod | $($rows.Count) | [online]($rurl) |")
    "converted $done/$($folders.Count): $title" | Out-Host
}

Set-Content -Path (Join-Path $rootDir 'INDEX.md') -Value $master.ToString() -Encoding UTF8
'master index written' | Out-Host
