# Workspace instructions, commands and Python skills

## Instructions

Pylon reads personal instructions from its configured home (normally `~/.pylon`) before workspace instructions. In each directory the first nonempty file wins, in this order.

1. `AGENTS.override.md`
2. `AGENTS.md`
3. `CLAUDE.md`
4. `.claude/CLAUDE.md`

Add personal Markdown rules under `~/.pylon/rules/`. Workspace rules load from `.pylon/rules/` followed by `.claude/rules/`. Each tree is recursive and sorted by relative path. A Claude rule with a `paths:` selector in its YAML header advertises its path and selector to the model. The model reads the rule when working on matching files. The combined instruction content has a 128 KiB budget. Skipped files produce diagnostics.

When working in a subdirectory, the model can call `harness.instructions_for("packages/ui")`. It returns additional instruction files and rules from `packages/` through `packages/ui/`, in that order. Both root and nested discovery are bounded by the selected workspace. Files are read again on the next model request or SDK call.

## Slash commands

The following `.pylon/prompts/review-change.md` defines a review command.

```markdown
---
description: Review a change against its acceptance criteria
argument-hint: "[change] [criteria...]"
---
Review $1 against these criteria: ${@:2}.
```

Typing `/review-change "dark mode" contrast keyboard` expands to “Review dark mode against these criteria: contrast keyboard.” Quote multiword arguments. Prime-style templates support one-based `$1`, `$2`, all arguments with `$@` or `$ARGUMENTS`, and slices with `${@:start:length}`. Substituted arguments are literal text.

| Resource | Personal directory | Workspace directory |
| --- | --- | --- |
| Prime-style prompt templates | `~/.pylon/prompts/` | `.pylon/prompts/`, `.prime/agent/prompts/` |
| Claude-style command files | `~/.claude/commands/` | `.claude/commands/` |
| Skill directories containing `SKILL.md` | `~/.pylon/skills/`, `~/.claude/skills/` | `.pylon/skills/`, `.agents/skills/`, `.claude/skills/` |

Command and prompt files live directly in their directory. Claude-style files use `$0` for the first argument. Flat Markdown commands default to manual visibility. The existing skill frontmatter and visibility settings apply. Personal resources take precedence over workspace resources. Within each scope, Pylon's skills take precedence over its prompts. The `/skills` panel shows the winning and shadowed entries. For a built-in command name, use `/skill:name` to invoke the custom one. The existing `skills.claude_compat` switch controls discovery of Claude commands and skills.

Pylon also ships `/skill-creator` for authoring a reusable Pylon skill and `/review-evidence` for tracing review findings to observable behavior. These inline Markdown skills are compiled into the daemon. All personal and workspace sources take precedence over them, and the usual visibility settings apply.

See [hooks-and-plugins.md](hooks-and-plugins.md) for lifecycle hooks, plugin bundles, marketplaces, and static subagent definitions (`agents/*.md`).

## Executable personal skills

A personal Pylon skill can include a `run.py` beside its `SKILL.md`. The following `~/.pylon/skills/count-lines/run.py` counts lines in a file.

```python
import sys
from pathlib import Path

print(len(Path(sys.argv[1]).read_text().splitlines()))
```

In the adjacent `SKILL.md`, describe when to count lines and supply the SDK call.

```python
result = skills.run("count-lines", "src/main.ts")
print(result["stdout"], result["stderr"])
```

The Python SDK looks up the active, model-visible personal entry and calls the existing `sh.run` API. It uses the worker's Python interpreter in isolated mode, passes literal arguments, and starts in the workspace. The return value includes `exit_code`, `stdout`, `stderr`, `timed_out` and `truncated`. Discovery and slash expansion only read metadata and text. Project skills can still describe scripts for the model to run through the ordinary shell tool.

## Local media in the TUI

`/attach <image-file>` adds one image to the current draft. The client recognizes PNG, JPEG, GIF and WebP by file signature. Paths can be workspace-relative, absolute, under `~/`, or local `file://` URLs. The whole argument is one path, including spaces. Matching outer quotes are optional.

`/attach-video <file>` runs local ffmpeg and adds up to six JPEG frames in chronological order. When ffprobe reports a positive duration, the client targets the beginning of each sixth of the video. Otherwise it targets 0, 2, 4, 6, 8 and 10 seconds. Short or sparse clips may yield fewer frames. Frames fit within 1024 × 1024 pixels, preserving aspect ratio. Temporary frame files are removed after loading, including on failure. Audio is omitted.

Both commands append to the draft. Submit the draft to send its caption and images to the model. A missing file, unsupported image, absent ffmpeg or decoding error appears in the TUI.

## Upstream references

- Prime Agent separates Markdown prompt expansion from Python skill package discovery. Pylon follows the template argument numbering and uses an explicit personal script entry point for execution. [Template loader and renderer](https://github.com/PrimeIntellect-ai/prime-agent/blob/5efc589ffbd7b0017685b657059c321b304a5500/crates/pa-core/src/skills/prompt_templates.rs) · [Python skill discovery](https://github.com/PrimeIntellect-ai/prime-agent/blob/5efc589ffbd7b0017685b657059c321b304a5500/crates/pa-core/src/skills/discovery.rs)
- Codex chooses one instruction file at each directory level and assembles the levels from outermost to innermost. Pylon uses the selected workspace as its project boundary. [Codex instruction loader](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/src/agents_md.rs)
- Claude Code documents `.claude/commands/`, skill substitutions and `.claude/rules/` path selectors. Pylon's supported directories and invocation defaults are listed above. [Claude Code skills](https://code.claude.com/docs/en/skills) · [Claude Code rules](https://code.claude.com/docs/en/memory)
