import type { MouseEvent } from "@opentui/core"

export function onLeftClick(action?: () => void) {
  if (!action) return undefined
  return (event: MouseEvent) => {
    if (event.button !== 0) return
    // OpenTUI starts a selection even for a plain click on selectable text.
    if (event.isDragging && !event.target?.ctx.getSelection()?.isStart) return
    action()
  }
}
