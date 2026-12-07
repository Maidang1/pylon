# Components

## Overview
Provides reusable UI primitives, layout wrappers, SVG figure scaffolds, interactive demos, motion hooks, and navigation controls shared across pages, blog posts, podcast episodes, and research notes.

## Interface
- `ArchDiagram()` (renders `.diagram-scroll > svg.diagram` architecture overview of clients, `pylond`, LLM, sandboxed Python kernel, and `~/.pylon` storage) [`ArchDiagram.tsx:ArchDiagram`]
- `Post`, `PostSection`, `Figure`, `Arrows`, `Analogy`, `Quote`, `Code` (tech blog post contract, numbered section wrapper, scrollable SVG figure container, 5-marker `<defs>` helper, aside/quote/code blocks) [`Blog.tsx:Post`], [`Blog.tsx:PostSection`], [`Blog.tsx:Figure`], [`Blog.tsx:Arrows`], [`Blog.tsx:Analogy`], [`Blog.tsx:Quote`], [`Blog.tsx:Code`]
- `RoundTrips()` and `ModeExplorer()` (interactive round-trip comparison demo and 5-mode permission explorer) [`Demos.tsx:RoundTrips`], [`Demos.tsx:ModeExplorer`]
- `PylonMark({ size? })` (32x32 viewBox transmission tower SVG mark) [`Logo.tsx:PylonMark`]
- `prefersReducedMotion()`, `useInView`, `Reveal`, `stagger`, `useCountUp` (motion utilities, intersection-triggered reveal, and ease-out integer counter) [`Motion.tsx:prefersReducedMotion`], [`Motion.tsx:useInView`], [`Motion.tsx:Reveal`], [`Motion.tsx:stagger`], [`Motion.tsx:useCountUp`]
- `Chapter` (re-export from `./Reading`), `Episode`, `Host`, `Guest`, `Insert`, `ChapterSection`, `Code` (podcast episode contract and transcript primitives) [`Podcast.tsx:Chapter`], [`Podcast.tsx:Episode`], [`Podcast.tsx:Host`], [`Podcast.tsx:Guest`], [`Podcast.tsx:Insert`], [`Podcast.tsx:ChapterSection`], [`Podcast.tsx:Code`]
- `Chapter`, `scrollTo(id)`, `ChapterNav`, `PrevNext` (shared reading TOC, smooth/reduced-motion scrolling, and prev/next navigation) [`Reading.tsx:Chapter`], [`Reading.tsx:scrollTo`], [`Reading.tsx:ChapterNav`], [`Reading.tsx:PrevNext`]
- `Terminal()` (animated pylon TUI turn playback with replay control) [`Terminal.tsx:Terminal`]
- `ThemeToggle()` (light/dark theme toggle button) [`ThemeToggle.tsx:ThemeToggle`]

## Invariants
- `Arrowhead` marker `id="arrow"` and `<title id="arch-title">` must remain unique within `ArchDiagram` [`ArchDiagram.tsx:ArchDiagram`].
- `PostSection` and `ChapterSection` set DOM `id={chapter.id}` for `ChapterNav`/`scrollTo` anchor navigation [`Blog.tsx:PostSection`], [`Podcast.tsx:ChapterSection`].
- `Arrows` generates fixed marker IDs (`${id}-ink`, `${id}-accent`, `${id}-allow`, `${id}-deny`, `${id}-muted`) scoped by the caller-provided `id` [`Blog.tsx:Arrows`].
- `Segmented` assumes `value` exists in `options` and uses non-null assertion `options[next]!` on arrow-key wraparound; `ModeExplorer` defaults to `"ask"` and assumes `MODES` contains the selected id [`Demos.tsx:Segmented`], [`Demos.tsx:ModeExplorer`].
- `TOWER` SVG path geometry in `PylonMark` matches `public/favicon.svg` and relies on `.logo` / `.logo-tile` / `.logo-line` CSS rules [`Logo.tsx:PylonMark`].
- `useInView` is one-shot (disconnects `IntersectionObserver` once `inView` becomes `true`), and `useCountUp` skips animation when `prefersReducedMotion()` is `true` [`Motion.tsx:useInView`], [`Motion.tsx:useCountUp`].
- `PrevNext` returns `null` when both `prev` and `next` props are falsy [`Reading.tsx:PrevNext`].
- `Terminal` mounts all rows (`ROWS`, `OPTIONS`, `AFTER`, status line) up front and toggles `.on` to keep container height constant, jumping directly to `FINAL` when `prefersReducedMotion()` is `true` [`Terminal.tsx:Terminal`].
- `ThemeToggle` reads `document.documentElement.dataset.theme` (`"light" | "dark"`) first and falls back to `prefers-color-scheme`, assuming `index.html` restores saved theme before first paint [`ThemeToggle.tsx:currentTheme`].

## Side Effects
- `Segmented` reads DOM layout metrics (`offsetLeft`, `offsetWidth`) in `useLayoutEffect` and calls `element.focus()` on `ArrowLeft`/`ArrowRight` keydown [`Demos.tsx:Segmented`].
- `prefersReducedMotion` and `scrollTo` query `window.matchMedia`; `scrollTo` invokes `Element.scrollIntoView` [`Motion.tsx:prefersReducedMotion`], [`Reading.tsx:scrollTo`].
- `useInView` creates and disconnects a DOM `IntersectionObserver`; `useCountUp` schedules and cancels `requestAnimationFrame` callbacks [`Motion.tsx:useInView`], [`Motion.tsx:useCountUp`].
- `Terminal` registers and clears `window.setTimeout` timers in `useEffect` and observes viewport intersection via `useInView` [`Terminal.tsx:Terminal`].
- `ThemeToggle` subscribes to `matchMedia("(prefers-color-scheme: dark)")` change events, mutates `document.documentElement.dataset.theme`, and writes `localStorage` key `"pylon-theme"` inside a `try/catch` [`ThemeToggle.tsx:ThemeToggle`].

## Verification
- Run: `cd site && npm run build`
