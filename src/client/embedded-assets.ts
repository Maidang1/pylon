export interface EmbeddedRuntimeBundle {
  readonly history: string
  readonly version: string
  readonly buildId: string
  readonly daemonAssetPath: string
  readonly tuiAssetPath: string
  readonly pythonFiles: ReadonlyArray<{
    readonly relPath: string
    readonly assetPath: string
  }>
}

/**
 * Populated during `bun run build` by redirecting `./embedded-assets` to a
 * generated manifest containing Bun `{ type: "file" }` asset imports.
 * In dev and test runs, this stays `null` so repo-local binaries/scripts are used.
 */
export const EMBEDDED_RUNTIME: EmbeddedRuntimeBundle | null = null
