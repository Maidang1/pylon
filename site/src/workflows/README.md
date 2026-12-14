# Workflows

## Overview
Defines declarative documentation topics (`Workflow` objects) detailing Pylon's core execution workflows—clients, factory, goals, models, sessions, and workspace—complete with sequence diagrams, inline figures, and source-file references.

## Interface
- `Workflow` (`{ slug, title, summary, sections: { title, body }[], files: string[] }`) [`types.ts:Workflow`]
- `clients` covers execution, native RPC, all 104 Prime worker request names, lifecycle, ACP, A2A and daemon diagnostics [`clients.tsx`].
- `factory` covers RLM lifecycle, depth and concurrency, messaging, boards, machine formats, typed execution, recovery and the host bridge [`factory.tsx`].
- `goals` covers persistent goals, autonomous gates, loops, heartbeats, schedules, cron and restart behavior [`goals.tsx`].
- `models` covers account setup, five protocols, cloud routing, model metadata, reasoning, transport, context, retries, costs and media [`models.tsx`].
- `sessions` covers storage, imports and exports, branch navigation, input queues, side questions, shells and terminal controls [`sessions.tsx`].
- `workspace` covers rules, permissions, sandboxing, resources, MCP, hooks, plugins, review, refine and reporting [`workspace.tsx`].
- Every workflow links to `#tech/configuration`. The configuration handbook and parity catalog link back to the relevant workflow.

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
- Run `cd site && npm test && npm run build`. Check example formats with the implementation loader and review pages at desktop and mobile widths.
