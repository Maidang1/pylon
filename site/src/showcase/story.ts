export const chapters = [
  { id: "intro", label: "终端", start: 0, preview: 2.8, caption: "一个运行在本地的编程 Agent。" },
  { id: "plan", label: "/plan", start: 4, preview: 6.7, caption: "先理清问题，再动手。" },
  { id: "python", label: "Python", start: 8, preview: 11.5, caption: "把工具调用写成代码，下一步接着用。" },
  { id: "agents", label: "/rlm", start: 13, preview: 16, caption: "多个 Agent，并行工作。" },
  { id: "approval", label: "/diff", start: 18, preview: 19.5, caption: "每一次修改，由你决定。" },
  { id: "rewind", label: "/undo", start: 23, preview: 25, caption: "对话、变量和代码，一起回退。" },
  { id: "outro", label: "安装", start: 28, preview: 30, caption: "在本地，把代码写好。" },
] as const

export type Chapter = typeof chapters[number]["id"]
export const duration = 32
export const approvalTime = 20.5
export const passedTime = 21.6
export const undoTime = 24.4
export const redoTime = 26.6

export function frameAt(time: number) {
  const chapter = chapters.findLast(c => time >= c.start) ?? chapters[0]
  const undone = time >= undoTime && time < redoTime
  const applied = time >= approvalTime && !undone
  return { time, chapter, undone, applied, passed: applied && time >= passedTime }
}

export type Frame = ReturnType<typeof frameAt>
export type Focus = "kernel" | "variables" | "implementation" | "tests" | null
export type Actions = {
  pause: () => void
  jump: (chapter: Chapter) => void
  approve: () => void
  reject: () => void
  restore: (redo: boolean) => void
  focus: (panel: Focus) => void
  replay: () => void
}
export type ScreenProps = {
  frame: Frame
  actions: Actions
  rejected: boolean
  focus: Focus
}
