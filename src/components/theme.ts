import { SyntaxStyle } from "@opentui/core"

export const TUI_COLORS = {
  bg: "#0c0e14",
  surface: "#11151d",
  hl: "#1a202c",
  border: "#484f58",
  dimBorder: "#2b313a",
  fg: "#d9e0e8",
  dim: "#768390",
  accent: "#7aa2f7",
  green: "#9ece6a",
  greenBg: "#17261a",
  red: "#f7768e",
  redBg: "#2b161e",
  amber: "#e0af68",
  amberBg: "#292214",
  purple: "#bb9af7",
  cyan: "#7dcfff",
  selBg: "#283457",
  selFg: "#c0caf5",
} as const

export function createTuiSyntaxStyle(owner: ConstructorParameters<typeof SyntaxStyle>[2]): SyntaxStyle {
  return SyntaxStyle.fromStyles(
    {
      keyword: { fg: TUI_COLORS.purple, bold: true },
      string: { fg: TUI_COLORS.green },
      number: { fg: TUI_COLORS.amber },
      comment: { fg: TUI_COLORS.dim, italic: true },
      function: { fg: TUI_COLORS.cyan },
      type: { fg: TUI_COLORS.accent },
      operator: {},
      default: {},
    },
    owner,
  )
}
