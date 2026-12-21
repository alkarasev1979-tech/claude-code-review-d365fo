# Claude Code review for Dynamics 365 Finance & Operations

Automatic, evidence-based code review of **X++ pull requests** in Azure DevOps on your own D365 build VM.

Every pull request is compiled against the packages that are really deployed, checked with the best-practice
tool, and then reviewed by Claude with a metadata index of the whole application (standard, ISV and your own
code). The result is a **PDF report** attached to the pipeline run, with a recommendation, requirement
coverage and findings that say how they were verified. Nothing is posted to the PR and nothing is committed.

![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)
![Azure Pipelines](https://img.shields.io/badge/Azure%20Pipelines-self--hosted-0078d7)
![PowerShell 5.1](https://img.shields.io/badge/PowerShell-5.1-5391FE)

<p align="center"><img src="docs/images/sample-report.png" width="720" alt="First page of a sample review report"></p>

*First page of a [sample report](samples/sample-report.pdf), made from a fictional pull request.*

## What it does

- **Runs on every PR** into your target branch, through a Build validation branch policy.
- **Compiles the PR's own code** with `xppc` against the deployed packages, and runs `xppbp` on the changed
  objects only. Compile errors and BP warnings in changed objects become findings.
- **Reads the requirement**: the PR description and the linked work items (description, acceptance criteria),
  and reports, for each requirement point, whether the change meets it.
- **Looks things up instead of guessing**: through the [d365fo-mcp](https://github.com/dynamics365ninja/d365fo-mcp-server)
  server Claude reads standard method signatures, existing Chain of Command wrappers, indexes, references and
  security chains.
- **Reports with evidence**: every finding is tagged *Verified*, *From experience* or *Unknown*, has a severity
  (blocker, major, minor, nit) and a concrete suggestion. Older problems are marked *Pre-existing* and never block.
- **Applies your team's rules** from a plain Markdown file (`standards.md`) before Microsoft's general best practices.
- **Read-only**: Claude gets read and lookup tools only; the pipeline posts no comments and makes no commits.

## How it works

```mermaid
flowchart LR
    PR["Pull request"] -->|"Build validation policy"| P["Pipeline file in your D365 repo"]
    P -->|"extends"| T["pipelines/claude-review.yml"]
    subgraph VM["Self-hosted D365 build VM"]
        F["Fetch PR merge commit,<br/>diff and work items"] --> C["Compile the package<br/>(xppc)"]
        C --> B["Best-practice check<br/>(xppbp)"]
        B --> CL["Claude Code, headless,<br/>read-only tools"]
        CL --> R["HTML and PDF report"]
        IDX[("d365fo-mcp<br/>metadata index")] -.->|"lookups"| CL
    end
    T --> F
    R --> A["Pipeline artifact<br/>and run summary"]
    DB["Daily build"] --> PLD["PackagesLocalDirectory"]
    PLD --> RI["Re-index pipeline"]
    RI --> IDX
```

The review logic lives in this repository. Your D365 repository only gets one small pipeline file that
`extends` the template here and passes your values (package, prefix, paths, agent). See
[How it works](docs/how-it-works.md) for the details of each step and of the prompt.

## Requirements

| What | Notes |
|---|---|
| Azure DevOps with Azure Repos | The X++ code in a Git repository, packages under a `Metadata` folder |
| A self-hosted Windows build agent | Typically the D365 build VM: `PackagesLocalDirectory` deployed by your build, `xppc.exe` and `xppbp.exe` in its `bin` |
| Node.js 24 or later | Installed for all users |
| Claude Code | Installed in a folder the agent account can use |
| d365fo-mcp server | Cloned and indexed on the same VM |
| Claude access | A Claude subscription token (`claude setup-token`) **or** an Anthropic API key |
| Microsoft Edge | For the PDF; without it the report is still produced as HTML |

## Quick start

1. **Check the build VM** with the read-only script and install what it reports as missing:
   ```powershell
   powershell -ExecutionPolicy Bypass -File .\scripts\Test-ReviewAgent.ps1 -PackageName ContosoExt
   ```
2. **Import this repository** into your Azure DevOps project (Repos > Import repository).
3. **Create a variable group** `claude-review` with a secret `CLAUDE_CODE_OAUTH_TOKEN` or `ANTHROPIC_API_KEY`.
4. **Copy** [`examples/azure-pipelines-claude-review.yml`](examples/azure-pipelines-claude-review.yml) into your
   D365 repository, set your values, and create a pipeline from it.
5. **Authorize** the pipeline for the agent pool, the variable group and this repository.
6. **Add a Build validation policy** with that pipeline on your PR target branch.
7. **Schedule the re-index** with [`examples/azure-pipelines-mcp-reindex.yml`](examples/azure-pipelines-mcp-reindex.yml).

The [setup guide](docs/setup-guide.md) walks through every step, with the commands.

## Repository layout

```
pipelines/
  claude-review.yml          review template (all settings are parameters)
  mcp-reindex.yml            template that rebuilds the d365fo-mcp index
scripts/
  run-review.ps1             steps Fetch, Refs, Compile, BP, Claude
  build-report.ps1           review JSON -> HTML -> PDF (also renders locally)
  prompt.md                  the review instructions for Claude
  standards.md               your team's rules (example content)
  Test-ReviewAgent.ps1       read-only check of the build VM
examples/
  azure-pipelines-claude-review.yml   pipeline file for your D365 repository
  azure-pipelines-mcp-reindex.yml     scheduled re-index pipeline
samples/                     fictional review JSON, PR info and the rendered report
docs/                        setup guide, configuration, how it works, troubleshooting
```

## Documentation

- [Setup guide](docs/setup-guide.md): build VM, Azure DevOps, first test
- [Configuration](docs/configuration.md): all template parameters, secrets, prompt placeholders, team rules
- [How it works](docs/how-it-works.md): pipeline steps, review method, report format, security model
- [Troubleshooting](docs/troubleshooting.md)

## Security

- Claude runs with `Read`, `Grep`, `Glob` and the d365fo-mcp **lookup** tools only. Shell, file writes, web access
  and the d365fo-mcp build and write tools are blocked.
- The prompt treats the diff, the code, the PR description and tool output as untrusted data.
- The pipeline uses its job access token read-only. It posts nothing to the pull request and commits nothing.
- The Claude token or API key lives only in a secret pipeline variable.

## Limitations

- The review reads code and build logs; it does not run or test the change. The report lists what it could not check.
- The metadata index reflects the deployed packages at the last re-index, not the PR; the prompt tells Claude to
  read changed objects from the PR checkout.
- One agent runs reviews one after another. Large packages take a while to compile on a small VM.
- Findings are advisory. The reviewers decide.

## Roadmap

- Optional email of the report to the PR author
- Optional mode that posts selected findings as PR comments
- Other CI systems (GitHub Actions with a self-hosted runner)

## Acknowledgements

- [Claude Code](https://docs.anthropic.com/en/docs/claude-code/overview) by Anthropic
- [d365fo-mcp-server](https://github.com/dynamics365ninja/d365fo-mcp-server), the X++ metadata MCP server used for lookups

This project is not affiliated with or endorsed by Microsoft or Anthropic. Dynamics 365, Azure DevOps and
Microsoft Edge are trademarks of Microsoft; Claude is a trademark of Anthropic.

## License

[MIT](LICENSE)
