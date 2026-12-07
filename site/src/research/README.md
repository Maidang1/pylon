# Research

## Overview
Houses in-depth technical research note modules analyzing external agent architectures (such as OpenAI Codex Guardian) alongside Pylon's own design, exported as `Post` objects compatible with the shared blog/shelf renderer.

## Interface
- `codexGuardianNote` (exported `Post` metadata object with slug `"codex-guardian"`, 20 min read, 9 figures, `chapters: CHAPTERS`, `tldr`, `meta`, and `Body`) [`codex-guardian.tsx:codexGuardianNote`]
- `Body()` (internal React component rendering 10 `PostSection` chapters, 3 data tables `MODULES`, `FAILURES`, `VERSUS`, and 9 `Figure` diagrams) [`codex-guardian.tsx:Body`]
- `Src` and `Dir` (internal helper components rendering GitHub source and directory tree links) [`codex-guardian.tsx:Src`], [`codex-guardian.tsx:Dir`]
- `CHAPTERS` (and internal static tables `COMMIT`, `CODEX`, `CODEX_TREE`, `PYLON`, `MODULES`, `FAILURES`, `VERSUS`) [`codex-guardian.tsx:CHAPTERS`]

## Invariants
- `Body` indexes `CHAPTERS[0..9]!` directly across its 10 `PostSection` blocks, requiring `CHAPTERS` to contain 10 entries in matching order [`codex-guardian.tsx:Body`].
- `codexGuardianNote.figures` (`9`) and `chapters` (`CHAPTERS`) match the 9 numbered `Figure` components (`n=1..9`) and 10 `PostSection` blocks in `Body` [`codex-guardian.tsx:codexGuardianNote`].
- `Src` and `Dir` always resolve against pinned `openai/codex` commit `fcff6f6317b59220fa4a928b10c8f75cc706960d` and render external links with `target="_blank"` and `rel="noreferrer"` [`codex-guardian.tsx:Src`].

## Side Effects
- None

## Verification
- Run: `cd site && npm run build`
