# Configuration handbook

`#tech/configuration` presents searchable configuration groups. Each group records where settings live, when they apply, field defaults, a copyable example, implementation details and local evidence paths.

- `catalog.ts` owns the content and examples.
- `types.ts` defines the data contract and source URL helper.
- `guides.ts` maps parity features and command entry names to the six workflow pages.
- `../pages/Configuration.tsx` owns search, category filtering, the contents list and copy feedback. `?q=timeout_ms` opens a filtered view.

Verify each change against the current implementation. Keep user defaults, workspace settings, launch overrides and request settings distinct. Examples with model IDs and endpoints require the reader's own service configuration. Repository links point to remote main, so local unpushed changes can differ.

Run `npm test` and `npm run build` from `site/`. The configuration tests check source paths, JSON examples and workflow mappings. Validate TOML with the corresponding loader and check desktop and mobile interactions when changing the page.
