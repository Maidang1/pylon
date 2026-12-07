# Workflows

## Overview
Defines declarative documentation topics (`Workflow` objects) detailing Pylon's core execution workflows—clients, factory, goals, models, sessions, and workspace—complete with sequence diagrams, inline figures, and source-file references.

## Interface
- `Workflow` (`{ slug, title, summary, sections: { title, body }[], files: string[] }`) [`types.ts:Workflow`]
- `clients` (`Workflow` with slug `"clients"`, 5 sections covering `exec`, `acp`, `rpc`, and daemon protocols) [`clients.tsx:clients`]
- `factory` (`Workflow` with slug `"factory"`, 5 sections covering factory/scheduler/`rlm` workflows) [`factory.tsx:factory`]
- `goals` (`Workflow` with slug `"goals"`, 6 sections covering long tasks, `/goal`, `/loop`, gate, and `/schedule`) [`goals.tsx:goals`]
- `models` (`Workflow` with slug `"models"`, 7 sections covering `/config`, `/models`, `/attach-video`, media, and UI status) [`models.tsx:models`]
- `sessions` (`Workflow` with slug `"sessions"`, 5 sections covering `/tree`, `/fork`, `/steer`, `/btw`, and consult) [`sessions.tsx:sessions`]
- `workspace` (`Workflow` with slug `"workspace"`, 7 sections covering `/diff`, `/review`, `/refine`, package, MCP, and harness rules) [`workspace.tsx:workspace`]

## Invariants
- All workflow modules export static declarative data conforming to `Workflow` without runtime logic or state [`types.ts:Workflow`].
- Each workflow module declares a unique `slug` matching its filename and embeds static JSX sections using `Blog` and workflow figure (`Box`, `Sequence`) components [`clients.tsx:clients`].
- Embedded SVG `Sequence`/`Arrows` figures use distinct local `id` strings (`exec-status`, `factory-join`, `factory-outputs`, `goal-check`, `messages-tool`, `session-cut`, `steer-boundary`, `rules-order`) and sequential figure numbers `n` [`factory.tsx:factory`].
- Video-sampling diagram in `models` renders 6 timeline frame markers from the fixed array `[0, 3, 6, 9, 12, 15]` [`models.tsx:models`].
- `sessions` links internally to `#tech/blog/persistence` inside static JSX [`sessions.tsx:sessions`].
- Workflow content is static documentation mirroring CLI/slash/RPC contracts via markup and file lists [`workspace.tsx:workspace`].

## Side Effects
- None

## Verification
- Run: `cd site && npm run build`
