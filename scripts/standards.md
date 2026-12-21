# Team code review standards

Your team's own rules for the automatic review. The review gives them precedence over Microsoft's general X++ best
practices. Edit this file in your copy of the repository: the next PR review uses it.

Write rules as short, checkable statements. Remove a rule rather than keep one nobody follows.
Everything below is an EXAMPLE - replace it with your own conventions.

## Naming
- New objects carry the prefix `Cto` (for example `CtoFleetTable`).
- Extension classes are `final` and named `<Base>_<Kind>_Cto_Extension`, Kind = `Table`, `Form`, `Class`,
  `FDS_<DataSource>` or `FC_<Control>` (for example `CustTable_Table_Cto_Extension`).
- Labels go to the label file `ContosoExt` (`@ContosoExt:LabelId`); no hard-coded user-facing text.

## Code
- Integration classes log errors to the integration log table, not only with `error()`.
- Calls to external services go through the shared HTTP helper class, never `System.Net` directly.
- Batch jobs use SysOperation, not RunBaseBatch, for new code.

## Process
- Every PR is linked to a work item with acceptance criteria.
- Changes that need a database sync are mentioned in the PR description.

## Known exceptions (do not report)
- Pre-existing best-practice warnings in legacy classes that the PR does not touch.
