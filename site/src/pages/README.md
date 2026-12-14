# Pages

## Overview
Implements the top-level page views, shelf configurations, interactive parity/feature catalogs, and routeable article/episode/workflow container components for the documentation site.

## Interface
- `POSTS` (`Post[]` containing `persistencePost` and `permissionsPost`), `Shelf` type, `BLOG` (`Shelf` configured for `#tech/blog/`), and `PostPage({ post, shelf = BLOG })` [`Blog.tsx:POSTS`], [`Blog.tsx:Shelf`], [`Blog.tsx:BLOG`], [`Blog.tsx:PostPage`]
- `Configuration()` provides searchable fields, defaults, scope, examples and implementation evidence at `#tech/configuration`. Query links use `?q=...` [`Configuration.tsx`].
- `Features()` (renders feature cards, slash commands, keyboard shortcuts, workflow links, round-trips, mode explorer, and terminal preview) [`Features.tsx:Features`]
- `Parity()` (searchable and filterable command/flag parity explorer) [`Parity.tsx:Parity`]
- `EPISODES` (`Episode[]` containing `ep01` and `ep02`), `UPCOMING_EPISODES` (`[string, string][]`), and `EpisodePage({ episode })` [`Podcast.tsx:EPISODES`], [`Podcast.tsx:UPCOMING_EPISODES`], [`Podcast.tsx:EpisodePage`]
- `RESEARCH` (`Shelf` configured for `#research/` with `[codexGuardianNote]`) and `ResearchIndex()` [`Research.tsx:RESEARCH`], [`Research.tsx:ResearchIndex`]
- `Tech()` (technical architecture page with section TOC and static reference tables) [`Tech.tsx:Tech`]
- `TechIndex()` (technical hub linking blog posts, podcast episodes, and upcoming topics) [`TechIndex.tsx:TechIndex`]
- `workflows` (`[goals, factory, sessions, clients, models, workspace]`), `WorkflowList()`, and `WorkflowPage({ topic })` [`Workflows.tsx:workflows`], [`Workflows.tsx:WorkflowList`], [`Workflows.tsx:WorkflowPage`]
- `State` (`"已支持" | "部分支持" | "未提供"`), `CommandRow` tuple type, `slash`, `cli`, and `flags` command parity tables [`parity-commands.ts:State`], [`parity-commands.ts:CommandRow`], [`parity-commands.ts:slash`], [`parity-commands.ts:cli`], [`parity-commands.ts:flags`]

## Invariants
- `PostPage` resolves `PrevNext` neighbor links from `shelf.posts` around `posts.indexOf(post)` and prefixes `href`s with `shelf.base` [`Blog.tsx:PostPage`].
- `Features` renders static local catalog arrays `FEATURES`, `COMMANDS`, and `KEYS` alongside `WorkflowList`, `RoundTrips`, `ModeExplorer`, and `Terminal` [`Features.tsx:Features`].
- `Parity` restricts status filtering to `"全部"` plus `states` (`["已支持", "部分支持", "未提供"]`), matches trimmed terms case-insensitively against space-joined fields, and resets `<details>` open state via `key={... + searching}` [`Parity.tsx:Parity`], [`Parity.tsx:states`].
- `EpisodePage` resolves `PrevNext` links from `EPISODES` around `EPISODES.indexOf(episode)` and hardcodes host, guest, and branch metadata [`Podcast.tsx:EpisodePage`].
- `ResearchIndex` always prepends a static link to `#research/agent-parity` before mapping `RESEARCH.posts` [`Research.tsx:ResearchIndex`].
- `Tech` pairs TOC navigation buttons and `Section` containers using fixed anchor IDs in `SECTIONS` and renders static reference tables from `SOURCE` and `LIMITS` [`Tech.tsx:SECTIONS`].
- `TechIndex` numbers `UPCOMING_EPISODES` sequentially starting from `EPISODES.length + 1`, zero-padded to 2 digits [`TechIndex.tsx:TechIndex`].
- `WorkflowPage` always appends a `"对照源码与测试"` section listing `topic.files` and derives chapter IDs deterministically as `"${topic.slug}-${i + 1}"` [`Workflows.tsx:WorkflowPage`].
- `CommandRow` entries in `slash`, `cli`, and `flags` reference Prime Agent commit `35ca7fa9306b22c0d4c850a8c55c55edbd1fd618` line numbers and Pylon repo-relative file paths [`parity-commands.ts:CommandRow`].

## Side Effects
- `Parity` updates React local state (`filter` and `query`) on select and search input change events [`Parity.tsx:Parity`].
- `scrollTo` queries `document.getElementById(id)` and calls `scrollIntoView` with `behavior: "auto"` when `prefers-reduced-motion: reduce` matches or `"smooth"` otherwise [`Tech.tsx:scrollTo`].

## Verification
- Run `cd site && npm test && npm run build`. Set `PRIME_AGENT_SOURCE` to a checkout of the pinned Prime revision to verify upstream registry anchors.
