"""Bundled MACHINE.md files from Prime Agent 35ca7fa, prime-agent-runtime/src/rlm/machines.

The MIT License (MIT)

Copyright (c) 2025-2026 Prime Intellect Ltd.

Permission is hereby granted, free of charge, to any person obtaining a copy of
this software and associated documentation files (the "Software"), to deal in
the Software without restriction, including without limitation the rights to
use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of
the Software, and to permit persons to whom the Software is furnished to do so,
subject to the following conditions:

The above copyright notice and this permission notice shall be included in all
copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR
IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS
FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR
COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER
IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN
CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.

---

This software is a port of the Prime Agent TypeScript product, originally
Copyright (c) 2025 Mario Zechner, used under the MIT License.

"""

SEEDS = {
    "builder": r"""---
name: builder
description: Build a documented status report from parallel section writers and merge their drafts.
version: 1
author: Prime Agent
---

# builder

## What this machine does

Builds a documented status report from parallel section writers. One source child inspects the working tree and produces a short outline, one writer child drafts a section per outline line (up to eight in parallel), and a collector child assembles the sections into a single markdown report.

This is the fan-in example: `collect` waits on the joined `sections` text port until every writer settles, then merges them. No guards, no loops - the simplest multi-child shape the factory runs.

## How to run it

    result = await rlm.factory.run("builder")

Then watch progress with `await rlm.factory.status(result["run_id"])`. The collector's `merged` text is the latest settle answer of the `collect` state.

```machine-spec
{
  "run": {
    "budget_ms": 900000,
    "failure_policy": "escalate",
    "max_parallel": 8
  },
  "nodes": [
    {
      "id": "scope",
      "subagent": {
        "prompt": "Inspect the current working tree and produce a status outline. Count the changed files with `git status --porcelain`, the failing checks by reading the latest CI artifacts if present, and open questions worth flagging. Return a fenced json block of the form {\\\"outline\\\": [\\\"one short line about scope\\\", ...]} with at most five lines. Output only the json block.",
        "name": "builder-scope"
      },
      "outputs": [
        {
          "name": "outline",
          "type": "json"
        }
      ],
      "budget_ms": 240000
    },
    {
      "id": "notes",
      "subagent": {
        "prompt": "Draft one section of a status report for the current working tree using the outline below. Reply with the section text only: one short paragraph, no heading, no closing remarks.\\n\\n{outline}",
        "name": "builder-notes"
      },
      "inputs": [
        {
          "name": "outline",
          "type": "json",
          "from": "scope.outline"
        }
      ],
      "outputs": [
        {
          "name": "section",
          "type": "text"
        }
      ],
      "foreach": {
        "over": "outline",
        "max": 8
      },
      "budget_ms": 240000
    },
    {
      "id": "collect",
      "subagent": {
        "prompt": "You are given the joined section drafts below. Assemble them into one markdown report: add a `## Status` heading, keep each section as its own paragraph in the given order, and append a `## Follow-ups` list with the open questions. Reply with the final markdown only.",
        "name": "build-collector"
      },
      "inputs": [
        {
          "name": "sections",
          "type": "text",
          "from": "notes.section"
        }
      ],
      "outputs": [
        {
          "name": "merged",
          "type": "text"
        }
      ],
      "budget_ms": 240000
    }
  ]
}
```

""",
    "pr-manager": r"""---
name: pr-manager
description: Drive a pull request through review and fix cycles, then keep a resident watcher on it.
version: 1
author: Prime Agent
---

# pr-manager

## What this machine does

Drives a pull request through review and fix cycles. One entry child resolves the pull request URL, a reviewer child judges the diff, and a fixer child addresses the findings; the guarded loop alternates until the verdict approves or the bounded re-entries run out, then a resident watcher stays available for follow-ups.

This is the machine-form example: guarded transitions select the next state (`approved` true or false), `max_entries` bounds each loop state, the fixer's `fix_report` is an optional input on the reviewer's next re-entry (it binds only after the fixer settled at least once), and `monitoring` uses the `resident` lifecycle so its instance stays alive after approval instead of ending the run.

## How to run it

    result = await rlm.factory.run("pr-manager")

Then watch progress with `await rlm.factory.status(result["run_id"])`. The alternation count is bounded by `max_transitions` and by each loop state's `max_entries`; the run pauses (escalates) instead of spinning.

```machine-spec
{
  "run": {
    "budget_ms": 1800000,
    "failure_policy": "escalate",
    "max_parallel": 8,
    "max_transitions": 24
  },
  "states": [
    {
      "id": "entry",
      "entry": true,
      "subagent": {
        "prompt": "Identify the pull request under review for the current branch. Run `gh pr view --json url,title` for the current branch and return a fenced json block of the form {\\\"pr_url\\\": \\\"https://github.com/owner/repo/pull/N\\\"}. Output only the json block.",
        "name": "pr-entry"
      },
      "outputs": [
        {
          "name": "pr_url",
          "type": "json"
        }
      ],
      "budget_ms": 240000
    },
    {
      "id": "reviewing",
      "subagent": {
        "prompt": "Review the pull request at {pr_url} for merge-blocking defects. Fetch the diff with `gh pr diff` and judge correctness, regressions, and test gaps. When a fix report is bound below, verify the described fixes landed instead. Return a fenced json block of the form {\\\"verdict\\\": {\\\"approved\\\": <true|false>, \\\"findings\\\": [\\\"one sentence per finding\\\"]}}. Output only the json block.",
        "name": "pr-reviewing"
      },
      "inputs": [
        {
          "name": "pr_url",
          "type": "json",
          "from": "entry.pr_url"
        },
        {
          "name": "fix_report",
          "type": "json",
          "from": "fixing.fix_report",
          "optional": true
        }
      ],
      "outputs": [
        {
          "name": "verdict",
          "type": "json"
        }
      ],
      "max_entries": 4,
      "budget_ms": 240000
    },
    {
      "id": "fixing",
      "subagent": {
        "prompt": "Address the review findings in the verdict below. This state can run again (a retry or a later review round) over a working tree an earlier attempt already changed: start from `git status` and `git diff`, keep the changes that already address a finding, and revert half-finished edits before making new ones. Make the smallest targeted fixes in the working tree, run the relevant tests, and reply with a fenced json block of the form {\\\"fix_report\\\": {\\\"fixed\\\": [\\\"finding that was addressed\\\"], \\\"skipped\\\": [\\\"finding left alone and why\\\"]}}. Output only the json block.\\n\\n{verdict}",
        "name": "pr-fixing"
      },
      "inputs": [
        {
          "name": "verdict",
          "type": "json",
          "from": "reviewing.verdict"
        }
      ],
      "outputs": [
        {
          "name": "fix_report",
          "type": "json"
        }
      ],
      "max_entries": 3,
      "budget_ms": 480000
    },
    {
      "id": "monitoring",
      "subagent": {
        "prompt": "Stay resident as the pull-request watcher for {pr_url}: inspect the checks with `gh pr checks` once, report their state in one line, and remain available for follow-up questions about the pull request.",
        "name": "pr-monitoring"
      },
      "inputs": [
        {
          "name": "pr_url",
          "type": "json",
          "from": "entry.pr_url"
        }
      ],
      "lifecycle": "resident"
    }
  ],
  "transitions": [
    {
      "from": "entry",
      "to": "reviewing"
    },
    {
      "from": "reviewing",
      "to": "fixing",
      "when": {
        "output": "verdict",
        "path": "approved",
        "op": "eq",
        "value": false
      }
    },
    {
      "from": "reviewing",
      "to": "monitoring",
      "when": {
        "output": "verdict",
        "path": "approved",
        "op": "eq",
        "value": true
      }
    },
    {
      "from": "fixing",
      "to": "reviewing"
    }
  ]
}
```

""",
    "review-sweep": r"""---
name: review-sweep
description: Sweep the changed files of a branch for review findings and merge them into one issue list.
version: 1
author: Prime Agent
---

# review-sweep

## What this machine does

Sweeps the current branch for review findings. One source child lists the changed files, a reviewer child reviews each file in parallel (up to eight at a time), and one aggregator child merges the per-file verdicts into a single issue list.

The review state is a `foreach`: the `files` input (a JSON list) expands to one reviewer instance per changed file (the `foreach.max` cap of 256 only bounds pathological diffs; `run.max_parallel: 8` is what bounds how many reviewers run at once), and every reviewer's one-line verdict joins into the `found` text port the aggregator reads.

## How to run it

Store a copy of this machine as a runtime instance and run it, or run the template directly from the library:

    result = await rlm.factory.run("review-sweep")

Then watch progress with `await rlm.factory.status(result["run_id"])`. The run finishes at quiescence; the aggregator's `issues` JSON is the latest settle answer of the `report` state.

```machine-spec
{
  "run": {
    "budget_ms": 900000,
    "failure_policy": "escalate",
    "max_parallel": 8
  },
  "nodes": [
    {
      "id": "files",
      "subagent": {
        "prompt": "List every file the current branch changes relative to the base branch. Run `git merge-base HEAD origin/main` first; when it resolves, list the changed files with `git diff --name-only <merge-base>`; when it does not, fall back to `git diff --name-only HEAD~1`. Return a fenced json block of the form {\\\"files\\\": [\\\"path/to/file\\\", ...]} with one entry per changed file. Output only the json block.",
        "name": "files-source"
      },
      "outputs": [
        {
          "name": "files",
          "type": "json"
        }
      ],
      "budget_ms": 240000
    },
    {
      "id": "review",
      "subagent": {
        "prompt": "Review the changed file {files} for merge-blocking defects: correctness bugs, regressions, unhandled error paths, and missing tests. Read the file in the working tree and judge the change itself. Reply with one short line: `<path>: <the most serious problem, or 'clean'>`.",
        "name": "file-reviewer"
      },
      "inputs": [
        {
          "name": "files",
          "type": "json",
          "from": "files.files"
        }
      ],
      "outputs": [
        {
          "name": "found",
          "type": "text"
        }
      ],
      "foreach": {
        "over": "files",
        "max": 256
      },
      "budget_ms": 240000
    },
    {
      "id": "report",
      "subagent": {
        "prompt": "You are given the list of changed files and one review line per file below. Merge them into a fenced json block of the form {\\\"issues\\\": [{\\\"file\\\": \\\"path\\\", \\\"finding\\\": \\\"...\"}]} that lists every file whose review line is not clean, and add a `clean` count. Output only the json block.",
        "name": "review-aggregator"
      },
      "inputs": [
        {
          "name": "file_list",
          "type": "json",
          "from": "files.files"
        },
        {
          "name": "found",
          "type": "text",
          "from": "review.found"
        }
      ],
      "outputs": [
        {
          "name": "issues",
          "type": "json"
        }
      ],
      "budget_ms": 240000
    }
  ]
}
```

""",
}
