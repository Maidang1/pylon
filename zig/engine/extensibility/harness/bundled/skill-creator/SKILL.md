---
name: skill-creator
description: Create or revise a reusable Pylon skill when the user wants to save a repeatable workflow.
---
Find an existing skill for this workflow in the active workspace before creating a new one. Use the workspace scope unless the user requests a personal skill.

Write `.pylon/skills/<name>/SKILL.md` with flat frontmatter. Choose a lowercase hyphenated name and a description that says when to invoke it. In the body, capture decisions, required inputs and a concrete check for the result. A one-file prompt in `.pylon/prompts/` suits a task that only needs positional substitution.

Check the resulting name and description in skill discovery. Report its path and an example invocation. For a manual-only skill, explain where the user can find it in the skills panel.
