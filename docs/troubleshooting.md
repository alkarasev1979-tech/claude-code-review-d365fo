# Troubleshooting

Start with the read-only VM check, which lists every missing prerequisite with the command to fix it:

```powershell
powershell -ExecutionPolicy Bypass -File .\scripts\Test-ReviewAgent.ps1 -PackageName <package> -AgentName <agent>
```

| Symptom | Cause and fix |
|---|---|
| No "Claude code review" under the PR's *Checks* | The PR targets another branch, changes nothing under the policy's path filter, is a draft, or was created before the policy existed. Check the Build validation policy; use **Queue** on the check. |
| *"Variable group ... could not be found ... or has not been authorized for use"* | The group does not exist, has another name than `variableGroup`, or the pipeline is not authorized for it. PR runs cannot ask for approval: authorize in advance (setup guide 3.6). |
| Run waits with "needs permission" | Authorize the agent pool, the variable group and the tools repository for the pipeline, or click **View > Permit** on the run. |
| *"Repository ... not found"* / no access to the tools repository | The `name` under `resources` must be `<Project>/<repository>`. If the repository is private, the build service identities need **Read**, and the pipeline needs permission on it. |
| *"node : The term 'node' is not recognized"* | The agent account has no Node.js on its `PATH`. The scripts look for `node.exe` in Program Files; install Node.js for all users there, or restart the agent service (outside build hours) after installing so it picks up the machine `PATH`. |
| *"Neither ANTHROPIC_API_KEY nor CLAUDE_CODE_OAUTH_TOKEN is set"* | Add one of them to the variable group, as a secret. |
| Report says "Claude returned no output" or "output could not be parsed" | Token expired (subscription tokens last about a year) or the key is invalid. Create a new one and update the variable group. Check the log of the Claude step. |
| Claude stops early on a large PR | Raise `maxTurns`. |
| Queued for a long time | Your build or another review is running on the same agent. Check that the agent is online. |
| `git fetch` failed | The build service needs Read on the D365 repository; check *Project settings > Pipelines > Settings* (job authorization scope). |
| xppc compiles old code or reports a duplicate module | *Prepare reference packages* must list your package as excluded. Check `metadataFolder` and `packageName`. |
| `bp.log` missing | No BP-checkable objects of your model changed (extensions are not filtered). Normal. |
| Only HTML, no PDF | Headless Edge could not print. The script retries with `--no-sandbox` in two headless modes, which is needed under SYSTEM; the step log shows Edge's own error. Check that Microsoft Edge is installed for all users. |
| Requirement coverage says the requirement could not be read | Link a work item to the PR, or give the build service **View work items** on the area path. |
| Findings refer to outdated standard code | The re-index pipeline did not run after the build. Check its schedule (UTC) and its last run. |
| Reviews are slow | Compile time depends on the size of the package and the VM. Use a VM with more cores, or narrow the policy's path filter. |
