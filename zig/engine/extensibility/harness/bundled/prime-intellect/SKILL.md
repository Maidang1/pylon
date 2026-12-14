---
name: prime-intellect
description: Inspect and use an existing Prime CLI or SDK project for environments, evaluations and runs.
---
Locate the project's environment definition, dependency lock and documented invocation. Check the installed client first with `sh.run("prime --version")` and `sh.run("prime --help")`. Follow the installed command group's help for the operation the user requested. For SDK work inspect the project's installed version, examples and public signatures.

For an evaluation, verify the environment name, dataset split, model, sample count and scoring function. Prefer a small local validation before an authorized remote run. Before allocating paid resources or publishing artifacts, confirm the requested target and scope are clear. Keep credentials out of prompts, logs and command arguments.

Capture the run identifier and query its status. Distinguish a submission receipt from a successful run and report any missing result or interrupted evaluation.
