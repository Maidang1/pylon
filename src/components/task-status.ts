import { TUI_COLORS } from "./theme"

export function taskStatusStyle(status: string) {
  switch (status) {
    case "queued": return { glyph: "…", fg: TUI_COLORS.muted, bg: TUI_COLORS.surface }
    case "running": return { glyph: "●", fg: TUI_COLORS.cyan, bg: TUI_COLORS.surface }
    case "done": return { glyph: "✓", fg: TUI_COLORS.green, bg: TUI_COLORS.greenBg }
    case "failed": return { glyph: "✗", fg: TUI_COLORS.red, bg: TUI_COLORS.redBg }
    case "killed": return { glyph: "■", fg: TUI_COLORS.amber, bg: TUI_COLORS.amberBg }
    default: return { glyph: "?", fg: TUI_COLORS.dim, bg: TUI_COLORS.surface }
  }
}
