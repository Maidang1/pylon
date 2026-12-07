# Episodes

## Overview
Provides structured podcast episode metadata, chapter definitions, comparison tables, and transcript React components for the podcast section of the documentation site. Each episode module bundles metadata, source citations, and JSX transcript rendering into a single exported `Episode` object.

## Interface
- `ep01` (`Episode` bundle with slug `"ep01"`, number `"01"`, 10 chapters, and 8 sources) [`ep01.tsx:ep01`]
- `Transcript` (internal React component rendering 10 `ChapterSection` blocks) [`ep01.tsx:Transcript`]
- `CHAPTERS` (internal 10-item episode chapter list) [`ep01.tsx:CHAPTERS`]
- `TRADEOFFS` (internal 9-tuple tradeoffs table rows) [`ep01.tsx:TRADEOFFS`]
- `ep02` (`Episode` bundle with slug `"ep02"`, number `"02"`, 10 chapters, and 9 sources) [`ep02.tsx:ep02`]
- `Transcript` (internal React component rendering 10 `ChapterSection` blocks) [`ep02.tsx:Transcript`]
- `Verdict` (internal helper component rendering `<span className="verdict verdict-${v}">`) [`ep02.tsx:Verdict`]
- `CHAPTERS` (internal 10-item episode chapter list) [`ep02.tsx:CHAPTERS`]
- `MODES` (internal 5-row permission modes table data) [`ep02.tsx:MODES`]
- `TRADEOFFS` (internal 9-tuple tradeoffs table rows) [`ep02.tsx:TRADEOFFS`]

## Invariants
- `Transcript` helper `ch(i)` uses non-null assertion `CHAPTERS[i]!` assuming indices `0..9` exist in `CHAPTERS` [`ep01.tsx:Transcript`], [`ep02.tsx:Transcript`].
- `TRADEOFFS` row mapping uses the choice string as the unique React key [`ep01.tsx:TRADEOFFS`], [`ep02.tsx:TRADEOFFS`].
- `MODES` row mapping uses `m.mode` as the unique React key and passes `inWs`/`outWs`/`escalate` strings to `Verdict` for CSS class `verdict-${v}` [`ep02.tsx:MODES`].

## Side Effects
- None

## Verification
- Run: `cd site && npm run build`
