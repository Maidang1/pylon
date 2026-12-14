# Pylon Documentation Site (`site`)

## Overview
Static React + TypeScript + Vite documentation website for Pylon, featuring interactive demos, technical architecture notes, blog posts, research notes, workflow guides, and podcast transcripts. Configured with relative asset base paths so the compiled bundle deploys cleanly under arbitrary sub-paths.

## Interface
- Private ESM package `pylon-site` exposing `dev` (`vite`), `build` (`tsc --noEmit && vite build`), and `preview` (`vite preview`) scripts [`package.json:scripts`]
- Runtime dependencies include React, Three.js, React Three Fiber, Drei and GSAP with Vite/React/TypeScript toolchain [`package.json:dependencies`]
- Default Vite configuration enabling `@vitejs/plugin-react` with `base: "./"` [`vite.config.ts:default`]
- TypeScript compiler configuration (`ES2022`, `ESNext`, `bundler` resolution, `react-jsx`, `vite/client` types, `noEmit: true`) [`tsconfig.json:compilerOptions`]
- HTML5 document root providing `<div id="root"></div>`, module entrypoint `/src/main.tsx`, relative icon links, and Google Fonts links (`Inter`, `JetBrains Mono`) [`index.html:#root`], [`index.html:head`]
- `npm test` (Node 22.13+ or 24) checks the local pagination example, chapter seeks, 32-second camera loop and the command and worker indexes. Set `PRIME_AGENT_SOURCE` to an absolute path to a Prime Agent checkout at `35ca7fa` to also check each upstream worker name and source line offline.
- [src](./src/README.md) — Application source root (`App.tsx`, `main.tsx`, and all UI/content subpackages)

## Agent feature comparison

Open `#research/agent-parity` in the site preview. Search for a slash command, CLI option, skill, RPC request or local file. The status filter applies independently to features, commands, worker requests and skills. The 104 worker names are listed separately from the 126 CLI and terminal entries. See the [comparison guide](../docs/prime-agent-parity.md) for the evidence and scope of these ratings.

## Interactive homepage

The homepage loads [the 3D showcase](./src/showcase/ProductShowcase.tsx) separately from its WebGL scene. Three.js renders the shell and projects React terminal content with the same camera. The 32-second presentation uses local examples only. Use the chapter buttons to pause and inspect a step, drag the terminal to rotate it, or drag the dotted handle on a layer to change its spacing. The separate `#demo` exercise shares the pagination cases.

Edit [story.ts](./src/showcase/story.ts) for chapter times and [timeline.ts](./src/showcase/timeline.ts) for camera poses. Check playback at desktop and mobile widths, including the static reduced-motion start and the HTML fallback without WebGL.

## Invariants
- `vite.config.ts` fixes `base: "./"` so builds work under arbitrary sub-paths (such as GitHub Pages `/pylon/`) without hard-coding a repository name [`vite.config.ts:base`].
- `index.html` references icon assets with relative `./` paths (`./favicon.svg`, `./apple-touch-icon.png`) consistent with `base: "./"` [`index.html:head`].
- `build` script enforces `tsc --noEmit` type-checking prior to `vite build` [`package.json:scripts`].
- TypeScript enforces `strict`, `noUncheckedIndexedAccess`, and `verbatimModuleSyntax` across `["src", "vite.config.ts"]` [`tsconfig.json:include`].
- Pre-paint theme `<script>` only sets `document.documentElement.dataset.theme` when `localStorage.getItem("pylon-theme")` is strictly `"light"` or `"dark"`, swallowing storage exceptions [`index.html:script`].

## Side Effects
- Inline `<script>` in `<head>` synchronously reads `localStorage.getItem("pylon-theme")` and sets `document.documentElement.dataset.theme` before first paint [`index.html:script`].
- Document `<head>` initiates preconnect and stylesheet network requests to `https://fonts.googleapis.com` and `https://fonts.gstatic.com` [`index.html:head`].
- Module script `<script type="module" src="/src/main.tsx">` executes the application entrypoint, mounting `<StrictMode><App /></StrictMode>` into `#root` [`index.html:#root`].

## Verification
- Run: `cd site && npm run build`
