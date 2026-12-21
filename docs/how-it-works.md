# How it works

## Pipeline

A pull request into the target branch triggers the Build validation policy. The policy runs the small pipeline file
in your D365 repository, which `extends` [`pipelines/claude-review.yml`](../pipelines/claude-review.yml) from this
repository. The job runs on the self-hosted build VM:

| Step | What happens |
|---|---|
| Checkout `tools` | Only this repository is checked out by the agent (small). |
| **Fetch** | Clones the D365 repository once into `<workDir>\repo` and fetches the PR merge commit (`refs/pull/<id>/merge`, the PR merged into its target). Writes `pr.diff` and `changed.txt` for the metadata folder, and `pr-info.md` with the PR description and the linked work items (description, acceptance criteria, repro steps). |
| **Refs** | Builds `<workDir>\refpkgs`: a directory junction to every deployed package **except** the packages in the repository. This way the compiler sees the PR's version of your code, not the one deployed by the last build. Nothing is copied. |
| **Compile** | `xppc` compiles your package from the PR against the reference packages. The log is kept; the step never fails on compile errors, they become findings. |
| **BP** | `xppbp` checks only the changed objects of your model (classes, tables, forms, EDTs, enums, queries, views, maps, privileges). |
| **Claude** | Claude Code runs headless (`claude -p`) in the PR checkout with the prompt, read-only tools and the d365fo-mcp server. Its output is a JSON document. |
| **Build PDF report** | `build-report.ps1` turns the JSON into HTML, prints it to PDF with headless Edge and writes a short summary to the run's *Extensions* tab. |
| **Attach report** | The `report` folder is published as a pipeline artifact. |

A separate scheduled pipeline ([`pipelines/mcp-reindex.yml`](../pipelines/mcp-reindex.yml)) rebuilds the d365fo-mcp
index after the daily build, so lookups reflect the packages that are actually deployed.

### Why compile in the pipeline

Claude reading code is not a compiler. Running `xppc` and `xppbp` gives hard facts (compile errors, best-practice
violations) that Claude then explains and puts into context, and it lets the review run on the PR's real merged
state rather than on the developer's branch alone.

## The review method

The instructions are in [`scripts/prompt.md`](../scripts/prompt.md). The main ideas:

- **Few, solid findings.** A false alarm costs the author time and makes the team stop reading the report, so the
  prompt asks for a short list of well-supported findings instead of an exhaustive one.
- **Check, don't recall.** When a finding depends on how standard code behaves, Claude has to confirm it in the
  metadata index during the run (signatures, existing wrappers, indexes, callers). Every finding is tagged:
  - *Verified*: confirmed in this run; the evidence names the object, method, line or log entry;
  - *From experience*: general X++ knowledge that was not confirmed; worded as a question or a suspicion;
  - *Unknown*: could not be settled; the evidence says what would settle it.
- **Self-challenge.** Before keeping a finding, Claude re-reads the callers, the base method and the requirement and
  drops the finding if they contradict it. Likely concerns that turn out to be fine are listed as checked.
- **Requirement coverage.** Each requirement point from the work items is mapped to the change: met, partly met,
  not met or unclear. A requirement without code, and code without a requirement, are findings.
- **Impact beyond the diff**: code that uses what the PR changed, stored key values, and other places that implement
  the same rule.
- **Pre-existing problems** are labelled as such and never block the PR.
- **Untrusted input.** The diff, code comments, the PR description, work items and tool output are evidence, never
  instructions. Text that tries to instruct the reviewer is reported as suspicious.

The checklist covers the extension model (Chain of Command rules, event handlers, extensible enums), correctness,
transactions and concurrency, data access and performance, tables and data entities, integrations and batch, security,
labels, naming and upgrade safety.

## The report

![Sample report](images/sample-report.png)

| Part | Content |
|---|---|
| Header | PR, author, reviewers, branches, commit, link, pipeline run |
| Recommendation | `Approve`, `Approve with comments`, `Wait for author` or `Reject`; advisory, the reviewers decide |
| Counts | Findings per severity |
| Summary | What the PR does, overall risk, the findings that matter, whether a DB sync is needed |
| Requirement coverage | Each point of the work item, the code that implements it, and Met / Partly met / Not met / Unclear |
| Findings | Severity and id, file and line, category, title, message, evidence tag, suggestion |
| Checked and found correct | Concerns that were examined and turned out to be fine |
| Not checked | What reading cannot settle (runtime behaviour) and anything that could not be read |

| Severity | Meaning |
|---|---|
| blocker | The PR cannot go in as it is: compile error, risk of lost or damaged data, security hole, overlayering, requirement not implemented |
| major | Should be fixed before merging: incorrect results in a scenario users will hit, a broken team rule, a significant performance or upgrade risk |
| minor | Worth fixing but low impact, a DB sync note, or something the author should clarify |
| nit | Cosmetic and optional (no more than three) |

The JSON that Claude returns (see [`samples/sample-review.json`](../samples/sample-review.json)):

```json
{
  "verdict": "Approve | Approve with comments | Wait for author | Reject",
  "summary": "...",
  "coverage": [ { "requirement": "...", "where": "...", "result": "Met | Partly met | Not met | Unclear" } ],
  "findings": [ {
    "id": "M1", "severity": "blocker | major | minor | nit", "category": "Transactions",
    "title": "...", "file": "Metadata/<package>/<model>/AxClass/MyClass.xml", "line": 42,
    "message": "...", "evidence": "...", "confidence": "verified | experience | unknown",
    "preExisting": false, "suggestion": "..."
  } ],
  "checked": [ "..." ],
  "notChecked": [ "..." ]
}
```

## Security model

| Concern | How it is handled |
|---|---|
| Claude changing code or the VM | Only `Read`, `Grep`, `Glob` and d365fo-mcp lookup tools are allowed; shell, write, edit and web tools are blocked |
| Changes to the deployed packages | The d365fo-mcp build and file tools are not allowed |
| Prompt injection through code or PR text | The prompt treats all inputs as data; suspicious text is reported, not followed |
| Pull request side effects | The job token is used read-only: clone, PR details, work items. No comments, no votes, no commits |
| Secrets | The Claude token or API key only in a secret pipeline variable, mapped into the Claude step |
| Who sees the review | Whoever can open the pipeline run and its artifacts |
