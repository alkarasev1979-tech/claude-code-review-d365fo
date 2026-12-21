<#
.SYNOPSIS
    Builds the code-review report for one PR: review.txt (JSON from Claude) -> HTML -> PDF.

.DESCRIPTION
    Writes only to <OutDir>\report. In a pipeline it reads the PR title, author and reviewers from Azure DevOps
    (read-only); it posts nothing. Works in Windows PowerShell 5.1. The PDF is printed with headless Microsoft Edge.

    Outside a pipeline, pass -PrInfoFile to render a report locally, for example to preview a change to the layout
    or to the prompt's output:

        .\build-report.ps1 -ReviewFile ..\samples\sample-review.json -OutDir C:\temp\report -PrInfoFile ..\samples\sample-pr.json
#>
param(
    [Parameter(Mandatory)] [string]$ReviewFile,
    [Parameter(Mandatory)] [string]$OutDir,
    [string]$PrInfoFile = ''   # optional JSON: id, title, author, reviewers, source, target, url, commit, run
)

$reportDir = Join-Path $OutDir 'report'
New-Item -ItemType Directory -Force $reportDir | Out-Null
function ConvertTo-SafeHtml([string]$s) { [System.Net.WebUtility]::HtmlEncode($s) }

# ---- PR info (read-only REST call) ----
$prId = $env:SYSTEM_PULLREQUEST_PULLREQUESTID
$pr = $null
if ($PrInfoFile) {
    # Local rendering: take the PR details from a file and map them onto the shape of the REST response
    $pi = Get-Content $PrInfoFile -Raw -Encoding UTF8 | ConvertFrom-Json
    $prId = "$($pi.id)"
    $env:BUILD_SOURCEVERSION = $pi.commit; $env:BUILD_BUILDNUMBER = $pi.run
    $pr = [pscustomobject]@{
        title = $pi.title; sourceRefName = $pi.source; targetRefName = $pi.target
        createdBy = [pscustomobject]@{ displayName = $pi.author; uniqueName = $pi.authorEmail }
        reviewers = @($pi.reviewers | ForEach-Object { [pscustomobject]@{ displayName = $_; isContainer = $false } })
    }
}
elseif ($env:SYSTEM_ACCESSTOKEN -and $prId) {
    $uri = "$($env:SYSTEM_COLLECTIONURI)$([uri]::EscapeDataString($env:SYSTEM_TEAMPROJECT))/_apis/git/repositories/$($env:BUILD_REPOSITORY_ID)/pullRequests/$($prId)?api-version=7.1"
    try { $pr = Invoke-RestMethod -Uri $uri -Headers @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" } }
    catch { Write-Warning "Could not read PR info: $($_.Exception.Message)" }
}
$title     = if ($pr) { $pr.title } else { '(unknown)' }
$author    = if ($pr) { if ($pr.createdBy.uniqueName) { "$($pr.createdBy.displayName) <$($pr.createdBy.uniqueName)>" } else { "$($pr.createdBy.displayName)" } } else { '(unknown)' }
$reviewers = if ($pr -and $pr.reviewers) { ($pr.reviewers | Where-Object { -not $_.isContainer } | ForEach-Object { $_.displayName }) -join ', ' } else { '-' }
$source    = if ($pr) { $pr.sourceRefName -replace '^refs/heads/','' } else { $env:SYSTEM_PULLREQUEST_SOURCEBRANCH }
$target    = if ($pr) { $pr.targetRefName -replace '^refs/heads/','' } else { $env:SYSTEM_PULLREQUEST_TARGETBRANCH }
$prUrl     = if ($PrInfoFile) { "$($pi.url)" } elseif ($pr) { "$($env:SYSTEM_COLLECTIONURI)$($env:SYSTEM_TEAMPROJECT)/_git/$($env:BUILD_REPOSITORY_NAME)/pullrequest/$prId" } else { '' }

# ---- Claude output -> object ----
$raw = if (Test-Path $ReviewFile) { Get-Content $ReviewFile -Raw -Encoding UTF8 } else { '' }
$review = $null
$s = $raw.IndexOf('{'); $e = $raw.LastIndexOf('}')
if ($s -ge 0 -and $e -gt $s) { try { $review = $raw.Substring($s, $e - $s + 1) | ConvertFrom-Json } catch { } }

# Severity scale blocker > major > minor > nit; older outputs (error/warning/info) are mapped onto it
$sevMap = @{ blocker = 'blocker'; major = 'major'; minor = 'minor'; nit = 'nit'; error = 'blocker'; warning = 'major'; info = 'minor' }
$order  = @{ blocker = 0; major = 1; minor = 2; nit = 3 }
function Get-Severity($f) { $k = "$($f.severity)".ToLower(); if ($sevMap.ContainsKey($k)) { $sevMap[$k] } else { 'minor' } }
$findings = @()
if ($review -and $review.findings) { $findings = @($review.findings | Sort-Object { $order[(Get-Severity $_)] }, file, line) }
$count = [ordered]@{ blocker = 0; major = 0; minor = 0; nit = 0 }
foreach ($f in $findings) { $count[(Get-Severity $f)]++ }
$countText = (($count.Keys | ForEach-Object { "$($count[$_]) $_" }) -join ', ')
$verdict   = if ($review -and $review.verdict) { "$($review.verdict)" } else { 'No verdict' }
$verdictCls = switch -Regex ($verdict) { '^Approve$' { 'v-ok' } 'comments' { 'v-ok' } 'Wait' { 'v-wait' } 'Reject' { 'v-bad' } default { 'v-none' } }
$confText  = @{ verified = 'Verified'; experience = 'From experience'; unknown = 'Unknown' }

# ---- HTML ----
$rows = foreach ($f in $findings) {
    $sev  = Get-Severity $f
    $conf = "$($f.confidence)".ToLower()
    $tags = @()
    if ($confText.ContainsKey($conf)) { $tags += "<span class='tag t-$conf'>$($confText[$conf])</span>" }
    if ("$($f.preExisting)" -eq 'True') { $tags += "<span class='tag t-pre'>Pre-existing</span>" }
    "<tr class='$sev'><td class='sev'>$(ConvertTo-SafeHtml $sev)<br><span class='id'>$(ConvertTo-SafeHtml $f.id)</span></td>" +
    "<td class='loc'>$(ConvertTo-SafeHtml $f.file)<br><b>line $(ConvertTo-SafeHtml "$($f.line)")</b></td>" +
    "<td>$(ConvertTo-SafeHtml $f.category)</td>" +
    "<td>$(if ($f.title) { "<div class='ttl'>$(ConvertTo-SafeHtml $f.title)</div>" })$(ConvertTo-SafeHtml $f.message)" +
    "$(if ($f.evidence -or $tags) { "<div class='ev'>$($tags -join ' ') $(ConvertTo-SafeHtml $f.evidence)</div>" })" +
    "$(if ($f.suggestion) { "<div class='fix'><b>Suggestion:</b> $(ConvertTo-SafeHtml $f.suggestion)</div>" })</td></tr>"
}
function ConvertTo-HtmlList($items) {
    $li = @($items | Where-Object { $_ } | ForEach-Object { "<li>$(ConvertTo-SafeHtml "$_")</li>" })
    if ($li) { "<ul>$($li -join '')</ul>" } else { '<p>-</p>' }
}
$body = if ($review) {
    $cov = @($review.coverage | Where-Object { $_ })
    "<h2>Summary</h2><div class='summary'>$(ConvertTo-SafeHtml $review.summary)</div>" +
    $(if ($cov) {
        "<h2>Requirement coverage</h2><table><thead><tr><th>#</th><th>Requirement</th><th>Where in the change</th><th>Result</th></tr></thead><tbody>" +
        (($cov | ForEach-Object -Begin { $i = 0 } -Process { $i++; $r = "$($_.result)"; $rc = switch -Regex ($r) { '^Met' { 'r-ok' } 'Partly|Unclear' { 'r-part' } 'Not' { 'r-bad' } default { '' } }
            "<tr><td>$i</td><td>$(ConvertTo-SafeHtml $_.requirement)</td><td class='loc'>$(ConvertTo-SafeHtml $_.where)</td><td class='$rc'>$(ConvertTo-SafeHtml $r)</td></tr>" }) -join '') +
        "</tbody></table>"
    }) +
    "<h2>Findings ($($findings.Count))</h2>" +
    $(if ($findings) { "<table><thead><tr><th>Severity</th><th>Location</th><th>Category</th><th>Finding</th></tr></thead><tbody>$($rows -join '')</tbody></table>" } else { '<p>No issues found.</p>' }) +
    "<h2>Checked and found correct</h2>$(ConvertTo-HtmlList $review.checked)" +
    "<h2>Not checked</h2>$(ConvertTo-HtmlList $review.notChecked)<p class='note'>This review is based on reading the code and the build logs. The change has not been run or tested.</p>"
} else {
    "<h2>Review output could not be parsed</h2><p>Raw output from Claude:</p><pre>$(ConvertTo-SafeHtml $raw)</pre>"
}
$now = Get-Date -Format 'yyyy-MM-dd HH:mm'
$html = @"
<!DOCTYPE html><html><head><meta charset="utf-8"><title>Code review PR $prId</title><style>
body{font-family:Segoe UI,Arial,sans-serif;font-size:10.5pt;color:#222;margin:0}
h1{font-size:17pt;margin:0 0 4px} h2{font-size:13pt;border-bottom:1px solid #ccc;padding-bottom:3px;margin-top:18px}
.meta td{padding:1px 10px 1px 0;vertical-align:top} .meta td:first-child{color:#666;white-space:nowrap}
.verdict{display:inline-block;padding:4px 12px;border-radius:4px;font-weight:700;font-size:12pt;margin:8px 10px 4px 0}
.v-ok{background:#dff6dd;color:#107c10}.v-wait{background:#fff4ce;color:#8a6100}.v-bad{background:#fde2e1;color:#a4262c}.v-none{background:#eee;color:#555}
.counts span{display:inline-block;padding:2px 9px;margin-right:6px;border-radius:9px;font-weight:600}
.c-blocker{background:#fde2e1;color:#a4262c}.c-major{background:#ffe8d6;color:#a5470b}.c-minor{background:#e5f1fb;color:#0b5394}.c-nit{background:#eee;color:#555}
.summary{white-space:pre-wrap} table{border-collapse:collapse;width:100%} th{background:#f3f3f3;text-align:left}
th,td{border:1px solid #ddd;padding:5px;vertical-align:top} tr{page-break-inside:avoid}
.sev{font-weight:700;text-transform:uppercase;width:66px} .id{font-weight:400;color:#666;text-transform:none}
tr.blocker .sev{color:#a4262c} tr.major .sev{color:#a5470b} tr.minor .sev{color:#0b5394} tr.nit .sev{color:#666}
.loc{font-family:Consolas,monospace;font-size:8.5pt;word-break:break-all;width:28%} .ttl{font-weight:600;margin-bottom:2px}
.ev{margin-top:4px;color:#555;font-size:9pt} .fix{margin-top:4px;color:#245c2a;white-space:pre-wrap}
.tag{display:inline-block;padding:0 6px;border-radius:7px;font-size:8pt;font-weight:600}
.t-verified{background:#dff6dd;color:#107c10}.t-experience{background:#fff4ce;color:#8a6100}.t-unknown{background:#eee;color:#555}.t-pre{background:#e5f1fb;color:#0b5394}
.r-ok{color:#107c10;font-weight:600}.r-part{color:#8a6100;font-weight:600}.r-bad{color:#a4262c;font-weight:600}
ul{margin:4px 0;padding-left:20px} li{margin-bottom:2px} .note{color:#666;font-size:9pt}
pre{white-space:pre-wrap;font-size:8.5pt} .foot{margin-top:18px;color:#888;font-size:8.5pt}
</style></head><body>
<h1>Code review &ndash; Pull request $(ConvertTo-SafeHtml $prId)</h1>
<table class="meta">
<tr><td>Title</td><td>$(ConvertTo-SafeHtml $title)</td></tr>
<tr><td>Author</td><td>$(ConvertTo-SafeHtml $author)</td></tr>
<tr><td>Reviewers</td><td>$(ConvertTo-SafeHtml $reviewers)</td></tr>
<tr><td>Branches</td><td>$(ConvertTo-SafeHtml $source) &rarr; $(ConvertTo-SafeHtml $target)</td></tr>
<tr><td>Commit</td><td>$(ConvertTo-SafeHtml $env:BUILD_SOURCEVERSION)</td></tr>
<tr><td>Link</td><td>$(ConvertTo-SafeHtml $prUrl)</td></tr>
<tr><td>Generated</td><td>$now (pipeline run $(ConvertTo-SafeHtml $env:BUILD_BUILDNUMBER))</td></tr>
</table>
<div><span class="verdict $verdictCls">Recommendation: $(ConvertTo-SafeHtml $verdict)</span></div>
<p class="counts"><span class="c-blocker">$($count.blocker) blocker</span><span class="c-major">$($count.major) major</span><span class="c-minor">$($count.minor) minor</span><span class="c-nit">$($count.nit) nit</span></p>
$body
<p class="foot">Automated review by Claude Code (compile log, best-practice check and d365fo-mcp metadata). The recommendation is advisory; verify findings before acting on them.</p>
</body></html>
"@

$name = "CodeReview_PR$(if ($prId) { $prId } else { 'local' })_$(Get-Date -Format 'yyyyMMdd-HHmm')"
$htmlPath = Join-Path $reportDir "$name.html"
$pdfPath  = Join-Path $reportDir "$name.pdf"
[System.IO.File]::WriteAllText($htmlPath, $html, (New-Object System.Text.UTF8Encoding($false)))

# ---- PDF via headless Microsoft Edge ----
$edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if (-not $edge) { Write-Warning 'msedge.exe not found in Program Files' }
else {
    # The build agent runs as SYSTEM in session 0: the Chromium sandbox does not work there, so --no-sandbox is needed.
    # Try the new and the old headless mode; Edge's own messages go to edge-*.log for troubleshooting.
    $profileDir = Join-Path $OutDir 'edge-profile'
    Remove-Item $profileDir -Recurse -Force -ErrorAction SilentlyContinue
    foreach ($mode in '--headless=new', '--headless=old', '--headless') {
        $edgeArgs = @($mode, '--no-sandbox', '--disable-gpu', '--disable-extensions', '--disable-crash-reporter',
                      '--no-first-run', '--no-default-browser-check', '--no-pdf-header-footer', '--print-to-pdf-no-header',
                      "--user-data-dir=`"$profileDir`"", "--print-to-pdf=`"$pdfPath`"", "`"$([uri]$htmlPath)`"")
        $log = Join-Path $OutDir "edge$($mode -replace '[^a-z]','').log"
        $p = Start-Process -FilePath $edge -ArgumentList $edgeArgs -PassThru -WindowStyle Hidden `
                           -RedirectStandardOutput "$log.out" -RedirectStandardError $log
        if (-not $p.WaitForExit(120000)) { try { $p.Kill() } catch {}; Write-Warning "Edge $mode timed out" }
        Start-Sleep -Seconds 2   # Edge child processes may still be flushing the file
        if ((Test-Path $pdfPath) -and (Get-Item $pdfPath).Length -gt 0) { break }
        Write-Warning "Edge $mode produced no PDF (exit code $($p.ExitCode)). Edge output:"
        Get-Content $log -Tail 15 -ErrorAction SilentlyContinue | ForEach-Object { Write-Host "  $_" }
    }
}
if (Test-Path $pdfPath) { Write-Host "PDF report: $pdfPath" } else { Write-Host "##vso[task.logissue type=warning]PDF not created - the HTML report is still published: $htmlPath" }

# Show the summary on the pipeline run's page as well (no PR comment)
$md = Join-Path $reportDir 'summary.md'
$mdText = "### Code review PR $prId`n`n**Recommendation: $verdict.** $countText. Download the PDF from the run's *Artifacts*.`n`n" + $(if ($review) { $review.summary } else { 'Review output could not be parsed.' })
[System.IO.File]::WriteAllText($md, $mdText, (New-Object System.Text.UTF8Encoding($false)))
if ($env:TF_BUILD) { Write-Host "##vso[task.uploadsummary]$md" }
