# Posts

## Overview
Contains long-form technical blog post modules combining post metadata (`slug`, `chapters`, `figures`, `tldr`) with JSX article bodies and embedded architectural figures.

## Interface
- `efficiencyPost` (exported `Post` metadata object with slug `"efficiency"`, 7 chapters, 5 figures, 3-item `tldr`, `meta`, and `Body` component) [`efficiency.tsx:efficiencyPost`]
- `Body` (React component rendering 7 `PostSection` blocks and 5 `Figure` embeds for the Harness efficiency post, exposed as `efficiencyPost.Body`) [`efficiency.tsx:Body`]
- `permissionsPost` (exported `Post` metadata object with slug `"permissions"`, 10 chapters, 7 figures, 3-item `tldr`, and `Body` component) [`permissions.tsx:permissionsPost`]
- `Body` (React component rendering 10 `PostSection` blocks and 7 `Figure` embeds for the permissions post, exposed as `permissionsPost.Body`) [`permissions.tsx:Body`]
- `persistencePost` (exported `Post` metadata object with slug `"persistence"`, 8 chapters, 8 figures, 3-item `tldr`, and `Body` component) [`persistence.tsx:persistencePost`]
- `Body` (React component rendering 8 `PostSection` blocks and 8 `Figure` embeds for the persistence post, exposed as `persistencePost.Body`) [`persistence.tsx:Body`]

## Invariants
- `CHAPTERS` defines 7 `Chapter` entries (indices `0..6`) and `Body` indexes them with non-null assertion `CHAPTERS[i]!` for `PostSection` indices `0..6` [`efficiency.tsx:CHAPTERS`].
- `efficiencyPost.figures` (`5`) matches the 5 `Figure` components (`n=1..5`) rendered by `Body` [`efficiency.tsx:efficiencyPost`].
- `CHAPTERS` defines 10 `Chapter` entries (indices `0..9`) and `Body` indexes them with non-null assertion `CHAPTERS[i]!` for `PostSection` indices `0..9` [`permissions.tsx:CHAPTERS`].
- `permissionsPost.figures` (`7`) matches the 7 `Figure` components (`n=1..7`) rendered by `Body` [`permissions.tsx:permissionsPost`].
- `CHAPTERS` defines 8 `Chapter` entries (indices `0..7`) and `Body` indexes them with non-null assertion `CHAPTERS[i]!` for `PostSection` indices `0..7` [`persistence.tsx:CHAPTERS`].
- `persistencePost.figures` (`8`) matches the 8 `Figure` components (`n=1..8`) rendered by `Body` [`persistence.tsx:persistencePost`].

## Side Effects
- None

## Verification
- Run: `cd site && npm run build`
