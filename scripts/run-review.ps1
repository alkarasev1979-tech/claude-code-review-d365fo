<#
.SYNOPSIS
    Steps of the automatic Claude code review of a Dynamics 365 Finance & Operations (X++) pull request.

.DESCRIPTION
    Called step by step from pipelines/claude-review.yml on a self-hosted Azure DevOps agent (Windows PowerShell 5.1,
    usually running as SYSTEM on a D365 build VM). Every value that depends on your environment is a parameter;
    the pipeline template passes them from its own parameters.

      Fetch    clone the PR merge commit into <WorkDir>\repo, write the diff, the changed files and the requirement
               (PR description and linked work items) to <WorkDir>\out
      Refs     build <WorkDir>\refpkgs: junctions to every deployed package except the ones in the PR
      Compile  compile the PR's package with xppc against those reference packages
      BP       run the best-practice checker on the changed objects only
      Claude   run Claude Code headless with read-only tools and the d365fo-mcp metadata server

    Reads the PR, posts nothing, commits nothing.
#>
param(
    [Parameter(Mandatory)] [ValidateSet('Fetch', 'Refs', 'Compile', 'BP', 'Claude')] [string]$Step,
    [Parameter(Mandatory)] [string]$PackageName,                   # package (module) under review, e.g. ContosoExt
    [string]$ModelName      = '',                                  # model in that package; default = PackageName
    [string]$MetadataFolder = 'Metadata',                          # repository folder that holds the packages
    [string]$ObjectPrefix   = '',                                  # naming prefix of new objects, e.g. Cto
    [string]$LabelFileId    = '',                                  # label file of the model, e.g. ContosoExt
    [string]$PackagesDir    = 'K:\AosService\PackagesLocalDirectory',
    [string]$WorkDir        = 'C:\claude-review',
    [string]$ClaudePath     = 'C:\tools\npm\claude.cmd',
    [string]$McpServerDir   = 'C:\tools\d365fo-mcp-server',
    [string]$McpConfig      = '',                                  # default: <McpServerDir>\config\d365fo-mcp.json
    [int]$MaxTurns          = 80
)
$ErrorActionPreference = 'Continue'   # git/xppc write progress to stderr; exit codes are checked instead
if (-not $ModelName) { $ModelName = $PackageName }
if (-not $McpConfig) { $McpConfig = Join-Path $McpServerDir 'config\d365fo-mcp.json' }
$repo = Join-Path $WorkDir 'repo'
$out  = Join-Path $WorkDir 'out'
$ref  = Join-Path $WorkDir 'refpkgs'
$M    = Join-Path $repo $MetadataFolder
$metaRel = ($MetadataFolder -replace '\\', '/').Trim('/')
function Write-PipelineError([string]$msg) { Write-Host "##vso[task.logissue type=error]$msg" }
function Write-PipelineWarning([string]$msg) { Write-Host "##vso[task.logissue type=warning]$msg" }

# The agent often runs as SYSTEM, whose PATH may not contain Node.js (claude.cmd calls "node"): add it explicitly.
$node = @("$env:ProgramFiles\nodejs\node.exe", "${env:ProgramFiles(x86)}\nodejs\node.exe") |
        Where-Object { Test-Path $_ } | Select-Object -First 1
if ($node) { $env:Path = (Split-Path $node) + ';' + $env:Path }

switch ($Step) {

    'Fetch' {
        # Own clone in WorkDir. Build.SourceBranch of a PR validation build is refs/pull/<id>/merge.
        $auth = "http.extraheader=AUTHORIZATION: bearer $env:SYSTEM_ACCESSTOKEN"
        if (-not (Test-Path (Join-Path $repo '.git'))) {
            git -c $auth clone -q --no-checkout $env:BUILD_REPOSITORY_URI $repo
            if ($LASTEXITCODE) { Write-PipelineError 'git clone failed'; exit 1 }
        }
        git -C $repo -c $auth fetch -q --force --no-tags origin "+$($env:BUILD_SOURCEBRANCH):refs/remotes/pr/merge"
        if ($LASTEXITCODE) { Write-PipelineError "git fetch of $env:BUILD_SOURCEBRANCH failed"; exit 1 }
        git -C $repo checkout -q --force --detach refs/remotes/pr/merge
        git -C $repo clean -ffdxq
        if (Test-Path $out) { Remove-Item $out -Recurse -Force }
        New-Item -ItemType Directory -Force (Join-Path $out 'xppc') | Out-Null
        git -C $repo diff --unified=5 HEAD^1 HEAD -- $metaRel | Out-File (Join-Path $out 'pr.diff') -Encoding utf8
        git -C $repo diff --name-only HEAD^1 HEAD -- $metaRel | Out-File (Join-Path $out 'changed.txt') -Encoding utf8
        Write-Host 'Changed files:'; Get-Content (Join-Path $out 'changed.txt')

        # The requirement: PR text and linked work items (read-only REST calls with the job access token)
        $info = New-Object System.Collections.Generic.List[string]
        $prId = $env:SYSTEM_PULLREQUEST_PULLREQUESTID
        if ($prId -and $env:SYSTEM_ACCESSTOKEN) {
            $h    = @{ Authorization = "Bearer $env:SYSTEM_ACCESSTOKEN" }
            $base = "$($env:SYSTEM_COLLECTIONURI)$([uri]::EscapeDataString($env:SYSTEM_TEAMPROJECT))/_apis"
            function ConvertFrom-HtmlText([string]$s) {
                if (-not $s) { return '' }
                $s = $s -replace '(?i)<br\s*/?>|</p>|</div>|</li>|</h\d>', "`n" -replace '(?i)<li[^>]*>', '- ' -replace '<[^>]+>', ''
                ([System.Net.WebUtility]::HtmlDecode($s) -replace "`n{3,}", "`n`n").Trim()
            }
            try {
                $pr = Invoke-RestMethod -Headers $h -Uri "$base/git/repositories/$($env:BUILD_REPOSITORY_ID)/pullRequests/$($prId)?api-version=7.1"
                $info.Add("# Pull request $prId - $($pr.title)"); $info.Add('')
                $info.Add("$($pr.sourceRefName -replace '^refs/heads/','') -> $($pr.targetRefName -replace '^refs/heads/','')"); $info.Add('')
                $info.Add('## Description'); $info.Add($(if ($pr.description) { $pr.description } else { '(none)' })); $info.Add('')
            } catch { Write-PipelineWarning "Could not read the PR: $($_.Exception.Message)" }
            try {
                $refs = Invoke-RestMethod -Headers $h -Uri "$base/git/repositories/$($env:BUILD_REPOSITORY_ID)/pullRequests/$($prId)/workitems?api-version=7.1"
                $ids  = @($refs.value | ForEach-Object { $_.id }) | Select-Object -First 20
                if ($ids) {
                    $fields = 'System.Title,System.WorkItemType,System.State,System.Description,Microsoft.VSTS.Common.AcceptanceCriteria,Microsoft.VSTS.TCM.ReproSteps'
                    $wis = Invoke-RestMethod -Headers $h -Uri "$base/wit/workitems?ids=$($ids -join ',')&fields=$fields&errorPolicy=omit&api-version=7.1"
                    foreach ($wi in @($wis.value | Where-Object { $_ })) {
                        $f = $wi.fields
                        $info.Add("## Work item $($wi.id) - $($f.'System.WorkItemType'): $($f.'System.Title') ($($f.'System.State'))")
                        foreach ($pair in @(@('Description', 'System.Description'), @('Acceptance criteria', 'Microsoft.VSTS.Common.AcceptanceCriteria'), @('Repro steps', 'Microsoft.VSTS.TCM.ReproSteps'))) {
                            $t = ConvertFrom-HtmlText $f.($pair[1])
                            if ($t) { $info.Add("### $($pair[0])"); $info.Add($t) }
                        }
                        $info.Add('')
                    }
                } else { $info.Add('## Work items'); $info.Add('(no work item linked to the PR)') }
            } catch { Write-PipelineWarning "Could not read the linked work items: $($_.Exception.Message)"; $info.Add('(work items could not be read)') }
        } else { $info.Add('(not a PR build: no PR text or work items)') }
        $info -join "`n" | Out-File (Join-Path $out 'pr-info.md') -Encoding utf8
        Write-Host "Requirement context: $((Get-Item (Join-Path $out 'pr-info.md')).Length) bytes in pr-info.md"
    }

    'Refs' {
        # Reference folder = every deployed package EXCEPT the ones in the repository, so xppc compiles the PR's
        # code instead of the version deployed by the last build. Junctions only - nothing is copied.
        $own = (Get-ChildItem $M -Directory).Name
        New-Item -ItemType Directory -Force $ref | Out-Null
        foreach ($n in $own) { $l = Join-Path $ref $n; if (Test-Path $l) { cmd /c rmdir "$l" } }   # removes the link only
        Get-ChildItem $PackagesDir -Directory | Where-Object { $_.Name -notin $own } | ForEach-Object {
            $l = Join-Path $ref $_.Name
            if (-not (Test-Path $l)) { cmd /c mklink /J "$l" "$($_.FullName)" | Out-Null }
        }
        Write-Host "Reference packages: $((Get-ChildItem $ref -Directory).Count); excluded (from the PR): $($own -join ', ')"
    }

    'Compile' {
        & (Join-Path $PackagesDir 'bin\xppc.exe') "-metadata=$M" "-compilermetadata=$M" "-modelmodule=$PackageName" `
            "-referenceFolder=$ref" "-referenceFolder=$M" "-refPath=$M\$PackageName\bin" "-refPath=$PackagesDir\bin" `
            "-output=$out\xppc" "-log=$out\xppc.log"
        Write-Host "xppc exit code: $LASTEXITCODE"
        exit 0   # compile errors are reported in the review, not by failing the step
    }

    'BP' {
        $rx  = '^' + [regex]::Escape("$metaRel/$PackageName/$ModelName/") + '(Ax\w+)/([^/]+)\.xml$'
        $map = @{ AxClass = 'class'; AxTable = 'table'; AxForm = 'form'; AxEdt = 'edt'; AxEnum = 'enum'; AxQuery = 'query'
                  AxView = 'view'; AxMap = 'map'; AxSecurityPrivilege = 'securityprivilege' }
        $filters = @(Get-Content (Join-Path $out 'changed.txt') | ForEach-Object {
            if ($_ -match $rx -and $map[$Matches[1]]) { "$($map[$Matches[1]]):$($Matches[2])" } })
        if (-not $filters) { Write-Host "No BP-checkable objects of $ModelName changed"; exit 0 }
        Write-Host "BP check for: $($filters -join ' ')"
        & (Join-Path $PackagesDir 'bin\xppbp.exe') "-metadata=$M" "-module=$PackageName" "-model=$ModelName" "-packagesRoot=$ref" `
            "-compilerMetadata=$M" "-l=$out\bp.log" "-x=$out\bp.xml" @filters
        Write-Host "xppbp exit code: $LASTEXITCODE"
        exit 0
    }

    'Claude' {
        [Console]::OutputEncoding = [Text.Encoding]::UTF8
        $OutputEncoding = [Text.Encoding]::UTF8

        # Authentication: ANTHROPIC_API_KEY (Console, pay per use) or CLAUDE_CODE_OAUTH_TOKEN (subscription,
        # from "claude setup-token"). A variable missing from the variable group arrives as the literal "$(NAME)".
        foreach ($n in 'ANTHROPIC_API_KEY', 'CLAUDE_CODE_OAUTH_TOKEN') {
            $v = [Environment]::GetEnvironmentVariable($n)
            if (-not $v -or $v -like '$(*') { [Environment]::SetEnvironmentVariable($n, $null) }
        }
        if ($env:ANTHROPIC_API_KEY) { $env:CLAUDE_CODE_OAUTH_TOKEN = $null; Write-Host 'Claude authentication: API key' }
        elseif ($env:CLAUDE_CODE_OAUTH_TOKEN) { Write-Host 'Claude authentication: subscription token' }
        else { Write-PipelineError 'Neither ANTHROPIC_API_KEY nor CLAUDE_CODE_OAUTH_TOKEN is set in the variable group'; exit 1 }

        if (-not $node) { Write-PipelineError 'node.exe not found in Program Files (Node.js 24 or later is required)'; exit 1 }
        if (-not (Test-Path $ClaudePath)) { Write-PipelineError "Claude Code not found: $ClaudePath"; exit 1 }

        # d365fo-mcp server definition for this run (stdio, read-only lookups)
        $mcpFile = Join-Path $out 'mcp.json'
        @{ mcpServers = @{ d365fo = @{ type = 'stdio'; command = $node; args = @((Join-Path $McpServerDir 'dist\index.js'))
                                         env = @{ D365FO_CONFIG = $McpConfig } } } } |
            ConvertTo-Json -Depth 6 | Out-File $mcpFile -Encoding ascii

        # Team rules next to the other inputs (Claude can read only the repository and $out)
        $std = Join-Path $PSScriptRoot 'standards.md'
        if (Test-Path $std) { Copy-Item $std (Join-Path $out 'standards.md') -Force }

        # Fill the placeholders of prompt.md
        $target = 'the target branch'
        if ($env:SYSTEM_PULLREQUEST_TARGETBRANCH) { $target = $env:SYSTEM_PULLREQUEST_TARGETBRANCH -replace '^refs/heads/', '' }
        $values = [ordered]@{
            '{{OUT}}'       = $out
            '{{PACKAGE}}'   = $PackageName
            '{{MODEL}}'     = $ModelName
            '{{META_PATH}}' = "$metaRel/$PackageName/$ModelName"
            '{{PREFIX}}'    = $(if ($ObjectPrefix) { $ObjectPrefix } else { '(not set)' })
            '{{LABELFILE}}' = $(if ($LabelFileId) { $LabelFileId } else { '(not set)' })
            '{{TARGET}}'    = $target
        }
        $prompt = Get-Content (Join-Path $PSScriptRoot 'prompt.md') -Raw -Encoding UTF8
        foreach ($k in $values.Keys) { $prompt = $prompt.Replace($k, [string]$values[$k]) }
        $tools  = 'Read,Grep,Glob,mcp__d365fo__search,mcp__d365fo__get_object_info,mcp__d365fo__find_references,' +
                  'mcp__d365fo__extension_info,mcp__d365fo__validate_code,mcp__d365fo__get_knowledge,' +
                  'mcp__d365fo__security_info,mcp__d365fo__analyze_code'

        Set-Location $repo
        $prompt | & $ClaudePath -p --mcp-config $mcpFile --strict-mcp-config `
            --add-dir $out --allowedTools $tools --disallowedTools 'Bash,PowerShell,Write,Edit,WebFetch,WebSearch' `
            --max-turns $MaxTurns | Out-File (Join-Path $out 'review.txt') -Encoding utf8
        Write-Host "claude exit code: $LASTEXITCODE"
        if (-not (Test-Path (Join-Path $out 'review.txt')) -or (Get-Item (Join-Path $out 'review.txt')).Length -lt 10) {
            Write-PipelineError 'Claude returned no output (check the token or API key in the variable group)'
        }
    }
}
