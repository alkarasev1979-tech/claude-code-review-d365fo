# Configuration

Everything that depends on your environment is a parameter of the pipeline templates. You set the values in your own
pipeline files (copies of the files in [`examples/`](../examples)); the templates and scripts in this repository stay
unchanged.

## Review template: `pipelines/claude-review.yml`

| Parameter | Default | Description |
|---|---|---|
| `pool` | *(required)* | Agent pool of the build VM |
| `agentName` | *(empty)* | Pin the job to one agent of the pool (`Agent.Name` demand). Empty = any agent |
| `variableGroup` | `claude-review` | Variable group with the Claude secret |
| `packageName` | *(required)* | Package (module) under review, as the folder name under `metadataFolder` |
| `modelName` | *(empty = packageName)* | Model inside that package |
| `metadataFolder` | `Metadata` | Repository folder that contains the packages |
| `objectPrefix` | *(empty)* | Naming prefix of new objects. Used in the review instructions; empty = Claude infers it from the code |
| `labelFileId` | *(empty)* | Label file of the model (`@<labelFileId>:Label`). Same as above |
| `packagesDir` | `K:\AosService\PackagesLocalDirectory` | Deployed packages, with `bin\xppc.exe` and `bin\xppbp.exe` |
| `workDir` | `C:\claude-review` | Review workspace: PR clone, compile output, reports |
| `claudePath` | `C:\tools\npm\claude.cmd` | Claude Code, installed where the agent account can run it |
| `mcpServerDir` | `C:\tools\d365fo-mcp-server` | d365fo-mcp server (`dist\index.js`) |
| `mcpConfig` | *(empty)* | d365fo-mcp configuration file; empty = `<mcpServerDir>\config\d365fo-mcp.json` |
| `maxTurns` | `80` | Maximum agent turns for Claude. Raise for very large PRs |
| `compileTimeoutMinutes` | `60` | Timeout of the compile step |
| `jobTimeoutMinutes` | `180` | Timeout of the whole review job |

The artifact is named `code-review-PR<id>-<attempt>`, so a re-run of a failed job does not clash with the first run.

## Re-index template: `pipelines/mcp-reindex.yml`

| Parameter | Default | Description |
|---|---|---|
| `pool` | *(required)* | Same pool as the reviews |
| `agentName` | *(empty)* | Same agent as the reviews, so the two never run at the same time |
| `mcpServerDir` | `C:\tools\d365fo-mcp-server` | d365fo-mcp server folder |
| `timeoutMinutes` | `90` | Timeout of the index rebuild |

The schedule (`cron`, in UTC) is in your own pipeline file, because schedules must be in the pipeline that runs.

## Secrets (variable group)

| Variable | Description |
|---|---|
| `CLAUDE_CODE_OAUTH_TOKEN` | Long-lived subscription token from `claude setup-token` |
| `ANTHROPIC_API_KEY` | API key from the Anthropic Console |

Set one of them as a secret. If both are set, the API key is used. The Claude step logs which one it uses, never
the value.

## Team rules: `scripts/standards.md`

Plain Markdown that Claude reads before every review. The review gives these rules precedence over Microsoft's
general best practices. Typical content:

- naming conventions (prefix, extension class names, label file);
- code rules (shared helper classes, logging, framework choices);
- process rules (work item links, notes about DB sync);
- **known exceptions** that must not be reported.

Keep rules short and checkable. If two of your own sources disagree, the review reports it as a finding instead of
choosing one.

## Review instructions: `scripts/prompt.md`

The prompt has placeholders that `run-review.ps1` fills for every run:

| Placeholder | Filled with |
|---|---|
| `{{OUT}}` | `<workDir>\out`: the diff, changed files, logs, PR info, standards |
| `{{PACKAGE}}`, `{{MODEL}}` | `packageName`, `modelName` |
| `{{META_PATH}}` | `<metadataFolder>/<package>/<model>` |
| `{{PREFIX}}`, `{{LABELFILE}}` | `objectPrefix`, `labelFileId`, or "(not set)" |
| `{{TARGET}}` | The target branch of the pull request |

You can change the checklist, the "What NOT to report" list and the severity rules. Keep the **Output** section
as it is: `build-report.ps1` parses that JSON.

## Tools Claude may use

Set in the Claude step of `scripts/run-review.ps1`:

- allowed: `Read`, `Grep`, `Glob` and the d365fo-mcp lookups `search`, `get_object_info`, `find_references`,
  `extension_info`, `validate_code`, `get_knowledge`, `security_info`, `analyze_code`;
- blocked: `Bash`, `PowerShell`, `Write`, `Edit`, `WebFetch`, `WebSearch`.

Do not allow the d365fo-mcp build or file tools: they can change the deployed packages on the VM.
