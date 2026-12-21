# Setup guide

This guide sets up the automatic Claude code review for X++ pull requests in your own Azure DevOps project.
It takes about an hour, most of it waiting for the first metadata index.

Placeholders used below. Replace them with your own values:

| Placeholder | Example | Meaning |
|---|---|---|
| `<Project>` | `Fleet` | Your Azure DevOps project |
| `<D365 repo>` | `D365FO` | The repository that holds your X++ code and receives the pull requests |
| `<target branch>` | `main` or `develop` | The branch your pull requests go into |
| `<pool>` / `<agent>` | `D365 Build` / `BUILD-VM-01` | Agent pool and agent of the build VM |
| `<package>` | `ContosoExt` | Your package (module) under `Metadata` |

Contents:

1. [Before you start](#1-before-you-start)
2. [Prepare the build VM](#2-prepare-the-build-vm)
3. [Set up Azure DevOps](#3-set-up-azure-devops)
4. [First test](#4-first-test)
5. [Running it](#5-running-it)

---

## 1. Before you start

You need:

- **An Azure DevOps project** with your X++ code in an Azure Repos Git repository. The packages are in a folder
  (default `Metadata`) as `Metadata/<package>/<model>/Ax*/...xml`.
- **A Windows build VM with a self-hosted agent** where your build deploys `PackagesLocalDirectory`, typically
  `K:\AosService\PackagesLocalDirectory`, with `xppc.exe` and `xppbp.exe` in its `bin` folder. A standard D365 build
  VM already has all of that. Reviews run on this agent, one after another, between your builds.
- **Administrator access** to that VM (RDP).
- **Claude access**, one of:
  - a Claude subscription that supports Claude Code (the token comes from `claude setup-token`), or
  - an Anthropic API key from the [Anthropic Console](https://console.anthropic.com) (billed per use).

  For a review service shared by a team, an API key or a team plan is the usual choice. Check the terms of your plan.
- **Project Administrator** rights in Azure DevOps (to create pipelines, policies and permissions).

> The agent service on a build VM usually runs as **SYSTEM** or **NETWORK SERVICE**. That account cannot see
> programs installed in a user profile, and its `PATH` may not contain Node.js. This is why everything below
> is installed for all users or into a shared folder, and why the scripts locate `node.exe` themselves.

## 2. Prepare the build VM

RDP to the build VM and open **Windows PowerShell as Administrator**. Copy the `scripts` folder of this
repository to the VM (for example `C:\temp\scripts`).

### 2.1 Check the VM

```powershell
cd C:\temp\scripts
powershell -ExecutionPolicy Bypass -File .\Test-ReviewAgent.ps1 -PackageName <package> -AgentName <agent>
```

The script is **read-only**. For each prerequisite it reports OK, MISSING, WARN or INFO, prints the command that
fixes each missing item, and saves a report on the Desktop. Use the same paths as you will use in the pipeline
(`-PackagesDir`, `-McpServerDir`, `-WorkDir`, `-ClaudePath`; the defaults match the template defaults).

Install what is MISSING (sections 2.2 to 2.5), then run it again until nothing is MISSING.

### 2.2 Node.js

Install **Node.js 24 LTS or later** (x64 MSI) from [nodejs.org](https://nodejs.org) for all users, into the default
`C:\Program Files\nodejs`. d365fo-mcp requires Node.js 24.

### 2.3 Claude Code

Install Claude Code into a shared folder, so the agent account can run it:

```powershell
npm install -g @anthropic-ai/claude-code --prefix C:\tools\npm
C:\tools\npm\claude.cmd --version
```

If you choose another folder, pass it as `claudePath` in the pipeline (section 3.4).

### 2.4 d365fo-mcp server and its index

```powershell
git clone https://github.com/dynamics365ninja/d365fo-mcp-server C:\tools\d365fo-mcp-server
cd C:\tools\d365fo-mcp-server
npm install
npm run build
node .\dist\cli\index.js setup      # first-time wizard: point it at your PackagesLocalDirectory and models
node .\dist\cli\index.js index -y   # builds the metadata index (can take 15-60 minutes)
node .\dist\cli\index.js doctor     # checks the installation
```

The review uses the server in stdio mode with the configuration file `config\d365fo-mcp.json` (override with the
`mcpConfig` parameter). See the [d365fo-mcp documentation](https://github.com/dynamics365ninja/d365fo-mcp-server)
for its options.

### 2.5 Review workspace

```powershell
New-Item -ItemType Directory -Force C:\claude-review
```

The pipeline creates `repo`, `out`, `refpkgs` and `.claude` inside it. Put it on a drive with a few GB free: it
holds a clone of your repository and the compile output.

### 2.6 Claude authentication

**Option A, subscription token.** On any machine where you are signed in to Claude Code (it can be the VM,
under your own account):

```powershell
claude setup-token
```

A browser opens to sign in; the command then prints a long-lived token (valid for about a year). Copy it for
section 3.3. Never save it in a file or a repository.

**Option B, API key.** Create a key in the [Anthropic Console](https://console.anthropic.com) (Settings > API keys)
and copy it for section 3.3.

### 2.7 Smoke test (optional)

This checks Claude Code and d365fo-mcp together, read-only. Replace the token and the table name:

```powershell
$env:CLAUDE_CODE_OAUTH_TOKEN = 'PASTE-TOKEN-HERE'      # or: $env:ANTHROPIC_API_KEY = '...'
$env:CLAUDE_CONFIG_DIR = 'C:\claude-review\.claude-test'
@{ mcpServers = @{ d365fo = @{ type = 'stdio'; command = 'C:\Program Files\nodejs\node.exe'
   args = @('C:\tools\d365fo-mcp-server\dist\index.js')
   env = @{ D365FO_CONFIG = 'C:\tools\d365fo-mcp-server\config\d365fo-mcp.json' } } } } |
   ConvertTo-Json -Depth 6 | Set-Content C:\claude-review\mcp-test.json
'Use the d365fo search tool to find the table CustTable and tell me its model and table group. One line.' |
   C:\tools\npm\claude.cmd -p --mcp-config C:\claude-review\mcp-test.json --strict-mcp-config `
   --allowedTools "mcp__d365fo__search,mcp__d365fo__get_object_info" --max-turns 5
```

Expected: one line naming the model and the table group. Clean up afterwards:

```powershell
Remove-Item Env:CLAUDE_CODE_OAUTH_TOKEN, Env:ANTHROPIC_API_KEY -ErrorAction SilentlyContinue
Remove-Item C:\claude-review\mcp-test.json, C:\claude-review\.claude-test -Recurse -Force
```

## 3. Set up Azure DevOps

### 3.1 Bring this repository into your project

**Repos > (repository list) > Import repository**, clone URL
`https://github.com/alkarasev1979-tech/Claude-code-review-d365fo`, name `claude-code-review-d365fo`.

Your copy is where you tune the prompt and the team rules later; the D365 repository never needs to change for that.

> Alternative: reference the GitHub repository directly with a GitHub service connection. See the commented
> block in `examples/azure-pipelines-claude-review.yml`.

**If you make the repository private** (Security tab of the repository, inheritance off), keep **Read = Allow** for
`<Project> Build Service (<organization>)` and `Project Collection Build Service (<organization>)`: the pipelines
check it out.

### 3.2 Schedule the metadata index

Copy [`examples/azure-pipelines-mcp-reindex.yml`](../examples/azure-pipelines-mcp-reindex.yml) into any repository of
the project (for example next to the review file in your D365 repository) and edit:

- `cron`: in **UTC**, about 30 minutes after your daily build usually finishes;
- `branches.include`: the branch of that repository that holds the file;
- `name`: `<Project>/claude-code-review-d365fo`;
- `pool`, `agentName`, `mcpServerDir`.

The index must follow the deployed packages; a stale index makes Claude look up outdated standard code.

### 3.3 Variable group with the secret

**Pipelines > Library > + Variable group**, name `claude-review` (or another name, passed as `variableGroup`):

| Variable | Value |
|---|---|
| `CLAUDE_CODE_OAUTH_TOKEN` | The token from 2.6 option A, **or** |
| `ANTHROPIC_API_KEY` | The API key from 2.6 option B |

Click the lock icon to make the value **secret**, then **Save**. If both are set, the API key is used.

### 3.4 Pipeline file in your D365 repository

Copy [`examples/azure-pipelines-claude-review.yml`](../examples/azure-pipelines-claude-review.yml) to the root of
`<D365 repo>` and set at least:

| Parameter | Value |
|---|---|
| `name` (under `resources`) | `<Project>/claude-code-review-d365fo` |
| `pool` | `<pool>` |
| `agentName` | `<agent>` (or remove the line) |
| `packageName` | `<package>` |
| `objectPrefix`, `labelFileId` | Your naming prefix and label file (optional, used in the review instructions) |
| paths | Only if they differ from the defaults |

All parameters are described in [Configuration](configuration.md). Commit the file through a pull request into
`<target branch>`. It is outside `Metadata`, so it does not affect your build.

### 3.5 Create the two pipelines

**Pipelines > New pipeline > Azure Repos Git > Existing Azure Pipelines YAML file**:

| Pipeline | Repository | Path |
|---|---|---|
| `claude-review` | `<D365 repo>`, branch `<target branch>` | `/azure-pipelines-claude-review.yml` |
| `mcp-reindex` | the repository with the re-index file | its path |

For each: **Save** (not Run), then **... > Rename/move** to the name above.

### 3.6 Authorize the resources

Runs started by a pull request cannot wait for an approval: if a resource is not authorized, the run fails at once
(for example *"Variable group claude-review could not be found ... or has not been authorized for use"*).
Authorize both pipelines in advance:

| Resource | Where |
|---|---|
| Agent pool | **Project settings > Agent pools > `<pool>` > Security > Pipeline permissions > +** |
| Variable group | **Pipelines > Library > `claude-review` > Pipeline permissions > +** (`claude-review` only; avoid "Open access") |
| Tools repository | **Project settings > Repositories > claude-code-review-d365fo > Security > Pipeline permissions > +** |

Then run **mcp-reindex** once manually and check that it finishes green.

### 3.7 Run the review on every pull request

**Repos > Branches > `<target branch>` > ... > Branch policies > Build validation > +**:

| Setting | Value |
|---|---|
| Build pipeline | `claude-review` |
| Path filter | `/Metadata/*` (only PRs that change X++), or empty for every PR |
| Trigger | Automatic |
| Policy requirement | **Optional** (the review informs; it does not block completing the PR) |
| Build expiration | Never |
| Display name | `Claude code review` |

Draft pull requests do not trigger build validation.

### 3.8 Work items (for requirement coverage)

The review reads the PR description and the work items linked to the PR. The build service needs **View work items**
on their area path (Project settings > Project configuration > Areas > ... > Security). Without it the review still
runs and says that the requirement could not be read.

## 4. First test

1. Create a small pull request into `<target branch>` that changes one class of `<package>`.
2. The PR shows **Claude code review** under *Checks*. It is queued while your build runs on the same agent.
3. Open the run. Typical steps and times:

   | Step | Time | Look for |
   |---|---|---|
   | Fetch the pull request | 1-3 min | The changed files; `Requirement context: ... bytes` |
   | Prepare reference packages | < 1 min | Your package listed as excluded |
   | Compile the package (xppc) | 5-40 min | `xppc exit code` |
   | Best-practice check | 1-5 min | `xppbp exit code` or "No BP-checkable objects" |
   | Claude review | 3-15 min | `Claude authentication: ...`, `claude exit code: 0` |
   | Build PDF report | < 1 min | `PDF report: ...pdf` |

4. Download the report: run **Summary > Related > published** > artifact `code-review-PR<id>-<attempt>` > the `.pdf`.
   The run's **Extensions** tab shows a short summary.

How to read the report is described in [How it works](how-it-works.md#the-report).

## 5. Running it

**Tune the review.** Put your team's conventions in [`scripts/standards.md`](../scripts/standards.md) (naming, rules,
known exceptions); they take precedence over general best practices. General false positives go into the
"What NOT to report" section of [`scripts/prompt.md`](../scripts/prompt.md). Keep its JSON output format: the report
depends on it. Push to `main` of your copy; the next PR uses it.

**Preview a report locally** after changing the layout:

```powershell
.\scripts\build-report.ps1 -ReviewFile .\samples\sample-review.json -OutDir C:\temp\report -PrInfoFile .\samples\sample-pr.json
```

**Regular tasks**

| When | What |
|---|---|
| Every working day | The re-index pipeline refreshes the index after the build (automatic) |
| About once a year | A subscription token expires: run `claude setup-token` again and update the variable group |
| New Claude Code version | `npm install -g @anthropic-ai/claude-code --prefix C:\tools\npm` on the VM |
| New d365fo-mcp version | `node .\dist\cli\index.js update` in its folder, then run the re-index pipeline |
| Another or a new build VM | Run `Test-ReviewAgent.ps1`, install what is missing, change `pool`/`agentName`/paths in your pipeline files |

**Turn it off** temporarily by disabling the Build validation policy.

If something goes wrong, see [Troubleshooting](troubleshooting.md).
