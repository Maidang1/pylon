# Site Source (`site/src`)

## Overview
Application source root for the Pylon documentation site. Implements the React entrypoint (`main.tsx`), hash-based top-level router and navigation shell (`App.tsx`), and coordinates reusable UI components, pages, blog posts, podcast episodes, research notes, workflows, and SVG figures.

## Interface
- `App()` (exported React component providing the hash-routed site shell, header navigation, `ThemeToggle`, `Page` router, and footer) [`App.tsx:App`]
- `createRoot(...)` (application entrypoint mounting `<StrictMode><App /></StrictMode>` into DOM `#root`) [`main.tsx:createRoot`]
- [configuration](./configuration/README.md) — Searchable configuration fields, examples and workflow mappings
- [components](./components/README.md) — Reusable UI primitives, SVG figure wrappers, interactive demos, motion hooks, and reading navigation
- [episodes](./episodes/README.md) — Podcast episode metadata, chapter lists, comparison tables, and transcript components (`ep01`, `ep02`)
- [figures](./figures/README.md) — Inline SVG diagram fragments and `Box` / `Sequence` diagram wrappers
- [pages](./pages/README.md) — Top-level page views, shelf configs, parity command tables, and route containers
- [posts](./posts/README.md) — Long-form technical blog posts (`permissionsPost`, `persistencePost`)
- [research](./research/README.md) — Technical research notes (`codexGuardianNote`)
- [workflows](./workflows/README.md) — Declarative workflow documentation topics (`Workflow`, `clients`, `factory`, `goals`, `models`, `sessions`, `workspace`)

## Invariants
- Only `#tech`, `#tech/...`, `#research`, and `#research/...` hashes become page routes; all other hashes (including in-page anchors) resolve to `"features"` [`App.tsx:routeFromHash`].
- Top-level tab derives strictly from route: `"features"` -> `"features"`, `"research*"` -> `"research"`, all other routes -> `"tech"` [`App.tsx:tabOf`].
- Route dispatch follows fixed precedence in `Page`: `"features"` -> `Features`; `"research/agent-parity"` -> `Parity`; `"research/<slug>"` -> matching `RESEARCH.posts` `PostPage` or `ResearchIndex`; `"tech/configuration"` -> `Configuration`; `"tech/reference"` -> `Tech`; `"tech/workflows/<slug>"` -> `WorkflowPage`; `"tech/blog/<slug>"` -> `PostPage`; `"tech/<episode.slug>"` -> `EpisodePage` or `TechIndex` [`App.tsx:Page`].
- `hashchange` ignores updates where `routeFromHash()` equals the current route so in-page anchor navigation does not reset route or scroll [`App.tsx:App`].
- `Page` strips the query suffix when matching routes. Configuration listens for hash query changes to apply `q` and reset the category.
- Entrypoint assumes a non-null `#root` element exists in `document` at module evaluation time [`main.tsx:createRoot`].

## Side Effects
- Registers and cleans up a `window` `"hashchange"` event listener on mount/unmount [`App.tsx:App`].
- Calls `window.scrollTo({ top: 0 })` whenever the resolved page route changes [`App.tsx:App`].
- Mounts the React root into `document.getElementById("root")!` and imports `./styles.css` [`main.tsx:createRoot`].

## Verification
- Run `cd site && npm test && npm run build`.
