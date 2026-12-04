/** @jsxImportSource @opentui/react */
import { useTerminalDimensions } from "@opentui/react"
import { homedir } from "node:os"
import { basename } from "node:path"
import { TUI_COLORS } from "./theme"

export function WorkspaceHeader({ workspace, modelName }: { workspace: string; modelName: string }) {
  const { width } = useTerminalDimensions()
  const home = homedir()
  const inHome = workspace === home || workspace.startsWith(`${home}/`)
  const path = inHome ? `~${workspace.slice(home.length)}` : workspace
  const model = modelName.split("/").at(-1) ?? modelName
  // Leave room for the workspace even when the provider returns a long model ID.
  const modelWidth = Math.min(Bun.stringWidth(model), Math.floor(width * 0.4))
  const pathWidth = width - 2 - Bun.stringWidth("◆ pylon") - 2 - (modelWidth ? modelWidth + 2 : 0)
  const location = Bun.stringWidth(path) <= pathWidth ? path : basename(path) || path

  return (
    <box flexDirection="row" alignItems="center" paddingX={1} gap={2} height={1} overflow="hidden" flexShrink={0}>
      <text fg={TUI_COLORS.amber} flexShrink={0}>◆ pylon</text>
      <text fg={TUI_COLORS.fgBright} flexGrow={1} minWidth={0} height={1} wrapMode="none" truncate>{location}</text>
      {modelWidth > 0 && <text width={modelWidth} height={1} wrapMode="none" truncate fg={TUI_COLORS.muted}>{model}</text>}
    </box>
  )
}
