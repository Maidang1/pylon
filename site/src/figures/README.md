# Figures

## Overview
Provides inline SVG technical diagram fragments and sequence diagram wrappers used across blog posts, research notes, and workflow documentation pages. Diagram primitives compose reusable `<Arrows>` marker definitions from `../components/Blog` with custom `d-*` SVG styling.

## Interface
- `ContextTax`, `WindowFreeze`, `ModelAsymmetry`, `CompactSearch`, `HeadTailAndTui` (exported SVG fragment components for Harness efficiency figures) [`efficiency.tsx:ContextTax`]
- `GuardianRoles`, `WakeFlow`, `EvidenceSort`, `RiskMatrix`, `GuardianCage`, `ReviewerPool`, `StaleTimeline`, `ApproveNote`, `GuardianOverview` (exported SVG fragment components for Codex Guardian research figures) [`guardian.tsx:GuardianRoles`]
- `DoorAndWall`, `TwoAxes`, `SandboxLayers`, `EscalateFlow`, `SymlinkEscape`, `ReviewerView`, `ReviewFlow` (exported SVG fragment components for permissions figures) [`permissions.tsx:DoorAndWall`]
- `ThreeLanes`, `FileTree`, `RedoPanels`, `SnapshotRecords`, `SnapshotTimeline`, `ShadowGit`, `DiffRestore`, `CrashSteps` (exported SVG fragment components for persistence figures) [`persistence.tsx:ThreeLanes`]
- `Box` (exported SVG group component `Box({ x, y, width, name, detail, active = false })`) [`workflows.tsx:Box`]
- `Sequence` (exported diagram component `Sequence({ id, n, lanes, steps, caption })` returning a `Figure` wrapper) [`workflows.tsx:Sequence`]

## Invariants
- All exported components in `efficiency.tsx`, `guardian.tsx`, `permissions.tsx`, and `persistence.tsx` return bare React fragments of SVG elements styled with `d-*` CSS classes and must be rendered inside an outer `<svg>` or `Figure` container [`efficiency.tsx:ContextTax`], [`guardian.tsx:GuardianRoles`], [`permissions.tsx:DoorAndWall`], [`persistence.tsx:ThreeLanes`].
- Components using `Arrows` from `../components/Blog` rely on unique `id` props (`ef1`..`ef5`; `cg1`..`cg3`, `cg5`..`cg9`; `g1`..`g7`; `f1`, `f3`..`f6`; `Sequence` `id`) matching the SVG `url(#<id>-*)` marker references on lines and paths [`efficiency.tsx:ContextTax`], [`guardian.tsx:GuardianRoles`], [`permissions.tsx:DoorAndWall`], [`persistence.tsx:ThreeLanes`], [`workflows.tsx:Sequence`].
- `RiskMatrix` computes allow/deny cells strictly via `allow(r, a) => r < 2 || (r === 2 && a >= 2)` over 4 `risk_level` rows and 4 `user_authorization` columns [`guardian.tsx:RiskMatrix`].
- `DiffRestore` uses non-null assertions `cols[0]!` and `cols[3]!` tied to its 4-element `cols` array [`persistence.tsx:DiffRestore`].
- `Sequence` hardcodes 3 lane x-coordinates `[96, 356, 616]`, requiring `lanes` to be a 3-tuple and every step's `from`/`to` indices to be `0`, `1`, or `2` (indexed with non-null assertions `x[from]!` and `x[to]!`) [`workflows.tsx:Sequence`].
- `Sequence` computes SVG height as `64 + steps.length * 56` with fixed width `712`, and uses lane names and step labels as React keys (requiring uniqueness within a `Sequence`) [`workflows.tsx:Sequence`].

## Side Effects
- None

## Verification
- Run: `cd site && npm run build`
