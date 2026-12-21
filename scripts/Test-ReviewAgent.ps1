<#
.SYNOPSIS
    Checks a D365 build VM for everything the automatic Claude PR review needs, and lists what is missing.

.DESCRIPTION
    READ-ONLY. Installs nothing and changes nothing. For each prerequisite it reports OK / MISSING / WARN / INFO and
    prints the command that would fix each MISSING or WARN item. The full report is also written to a text file
    (default: the Desktop of the user running it).

    Run it on the build VM in Windows PowerShell 5.1, preferably "as Administrator" (some checks, such as the agent
    service account, need it). Use the same values as the parameters of your review pipeline:

        powershell -ExecutionPolicy Bypass -File .\Test-ReviewAgent.ps1 -PackageName ContosoExt -AgentName BUILD-VM-01

    No secrets are read: the agent's .credentials file is never opened, and only selected non-secret keys of the
    d365fo-mcp configuration are shown.
#>
param(
    [string]$PackagesDir  = 'K:\AosService\PackagesLocalDirectory',  # D365 packages (xppc, xppbp, your package)
    [string]$McpServerDir = 'C:\tools\d365fo-mcp-server',            # d365fo-mcp clone with its index
    [string]$WorkDir      = 'C:\claude-review',                       # review workspace
    [string]$ClaudePath   = 'C:\tools\npm\claude.cmd',               # Claude Code usable by the agent account
    [string]$PackageName  = '',                                       # your package; empty = skip the freshness check
    [string]$AgentName    = '',                                       # Azure DevOps agent name; empty = any agent
    [int]$MinFreeGB       = 10,                                       # free space wanted on the work and tools drives
    [string]$Report       = '',
    [switch]$SkipNetwork
)

$ErrorActionPreference = 'Continue'
$hostName = $env:COMPUTERNAME
if (-not $Report) {
    $desk = [Environment]::GetFolderPath('Desktop'); if (-not $desk -or -not (Test-Path $desk)) { $desk = $env:TEMP }
    $Report = Join-PathText $desk ("ReviewAgentCheck_{0}_{1}.txt" -f $hostName, (Get-Date -Format 'yyyyMMdd-HHmm'))
}
$results = New-Object System.Collections.Generic.List[object]

function Add-Result([string]$Area, [string]$Item, [string]$Status, [string]$Detail, [string]$Fix = '') {
    $results.Add([pscustomobject]@{ Area = $Area; Item = $Item; Status = $Status; Detail = $Detail; Fix = $Fix })
    $color = @{ OK = 'Green'; MISSING = 'Red'; WARN = 'Yellow'; INFO = 'Gray' }[$Status]
    Write-Host ("  {0,-8}{1,-34}{2}" -f $Status, $Item, $Detail) -ForegroundColor $color
}
function Write-Area([string]$Title) { Write-Host ''; Write-Host "== $Title" -ForegroundColor Cyan }

# Runs an executable with a timeout and returns its output (stdout + stderr), or $null.
function Invoke-Exe([string]$File, [string]$Arguments, [int]$TimeoutSec = 30) {
    $o = [IO.Path]::GetTempFileName(); $e = [IO.Path]::GetTempFileName()
    try {
        $p = Start-Process -FilePath $File -ArgumentList $Arguments -NoNewWindow -PassThru -RedirectStandardOutput $o -RedirectStandardError $e
        if (-not $p.WaitForExit($TimeoutSec * 1000)) { try { $p.Kill() } catch {}; return "(timed out after $TimeoutSec s)" }
        ((Get-Content $o -Raw -ErrorAction SilentlyContinue) + (Get-Content $e -Raw -ErrorAction SilentlyContinue)).Trim()
    } catch { $null } finally { Remove-Item $o, $e -Force -ErrorAction SilentlyContinue }
}
# Join-Path in PowerShell 5.1 fails when the drive does not exist; this only joins text
function Join-PathText([string]$Path, [string]$Child) { [IO.Path]::Combine($Path, $Child) }
function Get-FileVersionText([string]$Path) {
    try { $v = (Get-Item $Path).VersionInfo; if ($v.ProductVersion) { $v.ProductVersion } else { $v.FileVersion } } catch { '' }
}
function Format-Size([double]$Bytes) { if ($Bytes -ge 1GB) { '{0:N1} GB' -f ($Bytes / 1GB) } else { '{0:N0} MB' -f ($Bytes / 1MB) } }
function Test-InMachinePath([string]$Folder) {
    $mp = [Environment]::GetEnvironmentVariable('Path', 'Machine')
    @($mp -split ';' | Where-Object { $_ } | ForEach-Object { $_.TrimEnd('\') }) -contains $Folder.TrimEnd('\')
}

Write-Host "Claude PR review - build VM check on $hostName ($(Get-Date -Format 'yyyy-MM-dd HH:mm'))" -ForegroundColor White
Write-Host 'Read-only: nothing is installed or changed.' -ForegroundColor White

# ------------------------------------------------------------------ System
Write-Area 'System'
$os = Get-CimInstance Win32_OperatingSystem -ErrorAction SilentlyContinue
$cs = Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue
if ($os) { Add-Result 'System' 'Windows' 'INFO' "$($os.Caption) $($os.Version)" }
if ($cs) {
    $cores = $cs.NumberOfLogicalProcessors; $ram = [math]::Round($cs.TotalPhysicalMemory / 1GB)
    if ($cores -lt 4) { Add-Result 'System' 'CPU / RAM' 'WARN' "$cores logical CPUs, $ram GB RAM" 'Compile is slow below 4 cores; consider resizing the VM to 8 cores.' }
    else { Add-Result 'System' 'CPU / RAM' 'OK' "$cores logical CPUs, $ram GB RAM" }
}
$psv = $PSVersionTable.PSVersion
if ($psv.Major -eq 5) { Add-Result 'System' 'Windows PowerShell' 'OK' "$psv (the pipeline uses powershell.exe 5.1)" }
else { Add-Result 'System' 'PowerShell running this check' 'INFO' "$psv - the pipeline uses Windows PowerShell 5.1 (powershell.exe)" }
$isAdmin = ([Security.Principal.WindowsPrincipal][Security.Principal.WindowsIdentity]::GetCurrent()).IsInRole([Security.Principal.WindowsBuiltInRole]::Administrator)
if ($isAdmin) { Add-Result 'System' 'Run as Administrator' 'OK' 'yes' }
else { Add-Result 'System' 'Run as Administrator' 'WARN' 'no - some details (service account) may be missing' 'Re-run in "Windows PowerShell (Admin)" for complete results.' }
$tz = Get-TimeZone
Add-Result 'System' 'Time zone' 'INFO' "$($tz.Id) (UTC offset $($tz.BaseUtcOffset)) - pipeline schedules are in UTC"

# ------------------------------------------------------------------ Disks
Write-Area 'Disk space'
$drives = @('C:') + @($PackagesDir, $McpServerDir, $WorkDir, $ClaudePath | ForEach-Object { if ($_ -match '^([A-Za-z]:)') { $Matches[1].ToUpper() } }) |
          Select-Object -Unique
foreach ($d in $drives) {
    $ld = Get-CimInstance Win32_LogicalDisk -Filter "DeviceID='$d'" -ErrorAction SilentlyContinue
    if (-not $ld) { Add-Result 'Disk' "$d drive" 'MISSING' 'drive not found' "A configured path uses $d; adjust the parameters or attach the disk."; continue }
    $txt = "$(Format-Size $ld.FreeSpace) free of $(Format-Size $ld.Size)"
    $min = if ($d -eq 'C:') { 5GB } else { $MinFreeGB * 1GB }
    if ($ld.FreeSpace -lt $min) { Add-Result 'Disk' "$d free space" 'WARN' $txt "Free space on $d (at least $(Format-Size $min) recommended)." }
    else { Add-Result 'Disk' "$d free space" 'OK' $txt }
}

# ------------------------------------------------------------------ Tools
Write-Area 'Tools'
# Node.js: the scripts look in these places, because the agent (SYSTEM) may not have Node on its PATH
$nodeCandidates = @("$env:ProgramFiles\nodejs\node.exe", "${env:ProgramFiles(x86)}\nodejs\node.exe")
$node = $nodeCandidates | Where-Object { Test-Path $_ } | Select-Object -First 1
$nodeFix = 'Install Node.js 24 LTS or later (x64 MSI, all users) from https://nodejs.org into C:\Program Files\nodejs.'
if (-not $node) { Add-Result 'Tools' 'Node.js' 'MISSING' 'node.exe not found in Program Files' $nodeFix }
else {
    $nv = Invoke-Exe $node '--version' 15
    $num = [version](($nv -replace '^v', '') -replace '[^\d\.].*$', '')
    if ($num.Major -lt 24) { Add-Result 'Tools' 'Node.js' 'WARN' "$nv at $node - d365fo-mcp needs Node.js 24 or later" $nodeFix }
    else { Add-Result 'Tools' 'Node.js' 'OK' "$nv at $node" }
    $nodeDir = Split-Path $node
    if (Test-InMachinePath $nodeDir) { Add-Result 'Tools' 'Node.js in machine PATH' 'OK' $nodeDir }
    else { Add-Result 'Tools' 'Node.js in machine PATH' 'INFO' 'not in machine PATH - fine, the review scripts add it themselves' }
    $env:Path = $nodeDir + ';' + $env:Path     # for the version checks below (this process only)
    $npm = Join-PathText $nodeDir 'npm.cmd'
    if (Test-Path $npm) { Add-Result 'Tools' 'npm' 'OK' (Invoke-Exe 'cmd.exe' "/c `"$npm`" --version" 30) }
    else { Add-Result 'Tools' 'npm' 'MISSING' 'npm.cmd not next to node.exe' $nodeFix }
}

$git = (Get-Command git.exe -ErrorAction SilentlyContinue | Select-Object -First 1).Source
if (-not $git -and (Test-Path "$env:ProgramFiles\Git\cmd\git.exe")) { $git = "$env:ProgramFiles\Git\cmd\git.exe" }
if ($git) { Add-Result 'Tools' 'Git' 'OK' "$(Invoke-Exe $git '--version' 15) at $git" }
else { Add-Result 'Tools' 'Git' 'MISSING' 'git.exe not found' 'Install Git for Windows (64-bit, all users) from https://git-scm.com/download/win.' }

$edge = @("${env:ProgramFiles(x86)}\Microsoft\Edge\Application\msedge.exe", "$env:ProgramFiles\Microsoft\Edge\Application\msedge.exe") | Where-Object { Test-Path $_ } | Select-Object -First 1
if ($edge) { Add-Result 'Tools' 'Microsoft Edge (PDF printing)' 'OK' "$(Get-FileVersionText $edge) at $edge" }
else { Add-Result 'Tools' 'Microsoft Edge (PDF printing)' 'MISSING' 'msedge.exe not found - only the HTML report will be produced' 'Install Microsoft Edge (Enterprise MSI) for all users.' }

# ------------------------------------------------------------------ Claude Code
Write-Area 'Claude Code'
$claude = $ClaudePath
$claudeFix = "npm install -g @anthropic-ai/claude-code --prefix $(Split-Path $ClaudePath)"
if (Test-Path $claude) {
    $cv = Invoke-Exe 'cmd.exe' "/c `"$claude`" --version" 60
    if ($cv -and $cv -match '\d+\.\d+') { Add-Result 'Claude' 'Claude Code (agent account)' 'OK' "$cv at $claude" }
    else { Add-Result 'Claude' 'Claude Code (agent account)' 'WARN' "installed but '--version' failed: $cv" "Reinstall: $claudeFix" }
} else { Add-Result 'Claude' 'Claude Code (agent account)' 'MISSING' "$claude not found" $claudeFix }
$userClaude = Get-ChildItem 'C:\Users\*\AppData\Roaming\npm\claude.cmd' -ErrorAction SilentlyContinue | Select-Object -ExpandProperty FullName
if ($userClaude) { Add-Result 'Claude' 'Claude Code (per user)' 'INFO' "also in user profile(s): $($userClaude -join ', ') - used only for 'claude setup-token'" }

if (Test-Path $WorkDir) {
    Add-Result 'Claude' 'Review workspace' 'OK' $WorkDir
    $rep = Get-ChildItem (Join-PathText $WorkDir 'out\report') -Filter 'CodeReview_*' -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1
    if ($rep) { Add-Result 'Claude' 'Last review report' 'INFO' "$($rep.Name) ($($rep.LastWriteTime.ToString('yyyy-MM-dd HH:mm')))" }
    else { Add-Result 'Claude' 'Last review report' 'INFO' 'none yet (created by the first PR review)' }
} else { Add-Result 'Claude' 'Review workspace' 'MISSING' "$WorkDir not found" "New-Item -ItemType Directory -Force $WorkDir" }

# ------------------------------------------------------------------ D365 packages and X++ tools
Write-Area 'D365 packages and X++ tools'
if (-not (Test-Path $PackagesDir)) { Add-Result 'D365' 'PackagesLocalDirectory' 'MISSING' "$PackagesDir not found" 'Use -PackagesDir with the right path; the build must deploy packages there.' }
else {
    $pkgs = @(Get-ChildItem $PackagesDir -Directory -ErrorAction SilentlyContinue)
    Add-Result 'D365' 'PackagesLocalDirectory' 'OK' "$PackagesDir ($($pkgs.Count) packages)"
    foreach ($exe in 'xppc.exe', 'xppbp.exe') {
        $p = Join-PathText $PackagesDir "bin\$exe"
        if (Test-Path $p) { Add-Result 'D365' $exe 'OK' (Get-FileVersionText $p) }
        else { Add-Result 'D365' $exe 'MISSING' "$p not found" 'The D365 build tools must be installed on the VM (part of the D365 development/build environment).' }
    }
    if (-not $PackageName) { Add-Result 'D365' 'Your package' 'INFO' 'skipped (no -PackageName)' }
    else {
        $mbin = Join-PathText $PackagesDir "$PackageName\bin"
        if (Test-Path $mbin) {
            $last = (Get-ChildItem $mbin -File -ErrorAction SilentlyContinue | Sort-Object LastWriteTime -Descending | Select-Object -First 1).LastWriteTime
            $age = (New-TimeSpan -Start $last -End (Get-Date)).TotalDays
            $txt = "$PackageName\bin last updated $($last.ToString('yyyy-MM-dd HH:mm'))"
            if ($age -gt 3) { Add-Result 'D365' "$PackageName package" 'WARN' "$txt - older than 3 days" 'Check that the daily build still deploys packages to this VM.' }
            else { Add-Result 'D365' "$PackageName package" 'OK' $txt }
        } else { Add-Result 'D365' "$PackageName package" 'MISSING' "$mbin not found" 'The daily build must deploy the custom package to this VM.' }
    }
}

# ------------------------------------------------------------------ d365fo-mcp
Write-Area 'd365fo-mcp server and index'
$mcpFix = "git clone https://github.com/dynamics365ninja/d365fo-mcp-server $McpServerDir; cd $McpServerDir; npm install; npm run build; node .\dist\cli\index.js setup; node .\dist\cli\index.js index -y"
if (-not (Test-Path $McpServerDir)) { Add-Result 'MCP' 'd365fo-mcp folder' 'MISSING' "$McpServerDir not found" $mcpFix }
else {
    $pj = Join-PathText $McpServerDir 'package.json'
    $ver = ''; if (Test-Path $pj) { try { $ver = (Get-Content $pj -Raw | ConvertFrom-Json).version } catch {} }
    $last = ''; if ($git -and (Test-Path (Join-PathText $McpServerDir '.git'))) { $last = Invoke-Exe $git "-C `"$McpServerDir`" log -1 --format=%h_%ci" 20 }
    Add-Result 'MCP' 'd365fo-mcp folder' 'OK' "$McpServerDir version $ver $last"
    foreach ($rel in 'dist\index.js', 'dist\cli\index.js') {
        if (Test-Path (Join-PathText $McpServerDir $rel)) { Add-Result 'MCP' $rel 'OK' 'built' }
        else { Add-Result 'MCP' $rel 'MISSING' 'not built' "cd $McpServerDir; npm install; npm run build" }
    }
    $cfg = Join-PathText $McpServerDir 'config\d365fo-mcp.json'
    if (Test-Path $cfg) {
        $detail = 'present'
        try {
            $c = Get-Content $cfg -Raw | ConvertFrom-Json
            $keys = foreach ($k in 'type', 'packagePath', 'customModels', 'extensionPrefix', 'includeLabels') { if ($c.PSObject.Properties[$k]) { "$k=$(@($c.$k) -join ',')" } }
            if ($keys) { $detail = $keys -join '; ' }
        } catch { $detail = 'present (not valid JSON?)' }
        Add-Result 'MCP' 'config\d365fo-mcp.json' 'OK' $detail
    } else { Add-Result 'MCP' 'config\d365fo-mcp.json' 'MISSING' 'not found (the review uses D365FO_CONFIG = this file)' "Run the d365fo-mcp setup wizard: cd $McpServerDir; node .\dist\cli\index.js setup  (package path = $PackagesDir)" }
    $db = Join-PathText $McpServerDir 'data\xpp-metadata.db'
    if (Test-Path $db) {
        $dbi = Get-Item $db
        $txt = "$(Format-Size $dbi.Length), built $($dbi.LastWriteTime.ToString('yyyy-MM-dd HH:mm'))"
        $hours = (New-TimeSpan -Start $dbi.LastWriteTime -End (Get-Date)).TotalHours
        if ($hours -gt 72) { Add-Result 'MCP' 'Metadata index' 'WARN' "$txt - older than 3 days" "Check the mcp-reindex pipeline, or run: cd $McpServerDir; node .\dist\cli\index.js index -y" }
        else { Add-Result 'MCP' 'Metadata index' 'OK' $txt }
    } else { Add-Result 'MCP' 'Metadata index' 'MISSING' "$db not found" "cd $McpServerDir; node .\dist\cli\index.js index -y   (or run the mcp-reindex pipeline)" }
}

# ------------------------------------------------------------------ Azure DevOps agent
Write-Area 'Azure DevOps agent'
$svcs = @(Get-CimInstance Win32_Service -Filter "Name LIKE 'vstsagent%'" -ErrorAction SilentlyContinue)
if (-not $svcs) { Add-Result 'Agent' 'Agent service' 'MISSING' 'no vstsagent* service found' 'Install the Azure Pipelines agent as a service (or use the existing build agent of this VM).' }
foreach ($s in $svcs) {
    $mine = (-not $AgentName) -or ($s.Name -like "*$AgentName*")
    $st = if ($s.State -eq 'Running') { 'OK' } else { 'WARN' }
    Add-Result 'Agent' 'Agent service' $st "$($s.Name): $($s.State), runs as $($s.StartName)" $(if ($st -eq 'WARN') { "Start-Service '$($s.Name)'" } else { '' })
    $exe = ($s.PathName -replace '"', '') -replace '\s+--.*$', ''
    $root = Split-Path (Split-Path $exe)
    $agentFile = Join-PathText $root '.agent'     # agent settings (no secrets; .credentials is never read)
    if (Test-Path $agentFile) {
        try {
            $a = Get-Content $agentFile -Raw | ConvertFrom-Json
            $ok = if ((-not $AgentName) -or $a.agentName -eq $AgentName) { 'OK' } else { 'INFO' }
            Add-Result 'Agent' 'Agent settings' $ok "name $($a.agentName), pool id $($a.poolId), $($a.serverUrl), root $root"
        } catch { Add-Result 'Agent' 'Agent settings' 'INFO' "root $root (.agent not readable)" }
    }
    if (-not $mine) { Add-Result 'Agent' 'Expected agent name' 'INFO' "service name does not contain '$AgentName' - check -AgentName" }
}

# ------------------------------------------------------------------ Network
Write-Area 'Network (outbound HTTPS)'
if ($SkipNetwork) { Add-Result 'Network' 'Outbound 443' 'INFO' 'skipped (-SkipNetwork)' }
else {
    foreach ($h in 'api.anthropic.com', 'claude.ai', 'dev.azure.com', 'registry.npmjs.org', 'github.com') {
        $ok = $false
        try {
            $tcp = New-Object Net.Sockets.TcpClient
            $ar = $tcp.BeginConnect($h, 443, $null, $null)
            if ($ar.AsyncWaitHandle.WaitOne(5000) -and $tcp.Connected) { $ok = $true }
            $tcp.Close()
        } catch { }
        if ($ok) { Add-Result 'Network' "${h}:443" 'OK' 'reachable' }
        else { Add-Result 'Network' "${h}:443" 'MISSING' 'not reachable within 5 s' "Allow outbound HTTPS to $h (NSG / firewall / proxy)." }
    }
    $proxy = Invoke-Exe 'netsh.exe' 'winhttp show proxy' 15
    $ptxt = if ($proxy -match 'Direct access') { 'direct (no WinHTTP proxy)' } else { (($proxy -split "`n") | Where-Object { $_ -match 'Proxy' }) -join ' ' }
    Add-Result 'Network' 'WinHTTP proxy' 'INFO' $ptxt
}

# ------------------------------------------------------------------ Summary and report
$miss = @($results | Where-Object Status -eq 'MISSING')
$warn = @($results | Where-Object Status -eq 'WARN')
Write-Host ''
$sumColor = if ($miss) { 'Red' } elseif ($warn) { 'Yellow' } else { 'Green' }
Write-Host ("Result: {0} OK, {1} MISSING, {2} WARN" -f @($results | Where-Object Status -eq 'OK').Count, $miss.Count, $warn.Count) -ForegroundColor $sumColor

$lines = New-Object System.Collections.Generic.List[string]
$lines.Add("Claude PR review - build VM check")
$lines.Add("VM: $hostName   Date: $(Get-Date -Format 'yyyy-MM-dd HH:mm')   User: $env:USERDOMAIN\$env:USERNAME   Admin: $isAdmin")
$lines.Add("Parameters: PackagesDir=$PackagesDir  McpServerDir=$McpServerDir  WorkDir=$WorkDir  ClaudePath=$ClaudePath  PackageName=$PackageName  AgentName=$AgentName")
$lines.Add(("Result: {0} OK, {1} MISSING, {2} WARN" -f @($results | Where-Object Status -eq 'OK').Count, $miss.Count, $warn.Count))
$lines.Add('')
$lines.Add(($results | Format-Table Area, Status, Item, Detail -AutoSize -Wrap | Out-String -Width 250).TrimEnd())
$lines.Add('')
$lines.Add('WHAT TO INSTALL OR FIX (run as Administrator)')
$todo = @($results | Where-Object { $_.Status -in 'MISSING', 'WARN' -and $_.Fix })
if ($todo) { $i = 0; foreach ($t in $todo) { $i++; $lines.Add("$i. [$($t.Status)] $($t.Item): $($t.Fix)") } }
else { $lines.Add('Nothing - the VM has everything the review needs.') }
$lines.Add('')
$lines.Add('STILL TO CHECK BY HAND (not visible from the VM)')
$lines.Add('- Claude authentication: the variable group of the review has CLAUDE_CODE_OAUTH_TOKEN (less than a year old) or ANTHROPIC_API_KEY, as a secret.')
$lines.Add('- Pipeline permissions: the review pipeline may use the agent pool, the variable group and the tools repository.')
$lines.Add('- Tools repository: Read = Allow for the build service identities of the project ("<Project> Build Service", "Project Collection Build Service").')
$lines.Add('- Branch policy on the PR target branch: Build validation with the review pipeline.')
$lines.Add('- The re-index pipeline (schedule in UTC) runs after the daily build.')
$lines -join "`r`n" | Out-File -FilePath $Report -Encoding utf8

Write-Host ''
if ($todo) {
    Write-Host 'What to install or fix:' -ForegroundColor Yellow
    $i = 0; foreach ($t in $todo) { $i++; Write-Host "  $i. $($t.Item): $($t.Fix)" }
}
Write-Host ''
Write-Host "Report saved to: $Report" -ForegroundColor White
