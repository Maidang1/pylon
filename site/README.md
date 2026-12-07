# Pylon Documentation Site (`site`)

## Overview
Static React + TypeScript + Vite documentation website for Pylon, featuring interactive demos, technical architecture notes, blog posts, research notes, workflow guides, and podcast transcripts. Configured with relative asset base paths so the compiled bundle deploys cleanly under arbitrary sub-paths.

## Interface
- Private ESM package `pylon-site` exposing `dev` (`vite`), `build` (`tsc --noEmit && vite build`), and `preview` (`vite preview`) scripts [`package.json:scripts`]
- Runtime dependencies `react` and `react-dom` with Vite/React/TypeScript toolchain [`package.json:dependencies`]
- Default Vite configuration enabling `@vitejs/plugin-react` with `base: "./"` [`vite.config.ts:default`]
- TypeScript compiler configuration (`ES2022`, `ESNext`, `bundler` resolution, `react-jsx`, `vite/client` types, `noEmit: true`) [`tsconfig.json:compilerOptions`]
- HTML5 document root providing `<div id="root"></div>`, module entrypoint `/src/main.tsx`, relative icon links, and Google Fonts links (`Inter`, `JetBrains Mono`) [`index.html:#root`], [`index.html:head`]
- [src](./src/README.md) — Application source root (`App.tsx`, `main.tsx`, and all UI/content subpackages)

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
