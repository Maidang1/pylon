import "./terminal.css"
import { useEffect, useState } from "react"
import { DemoPrompt, type DemoCommand } from "./DemoPrompt"
import { Icon } from "./Icon"
import { prefersReducedMotion } from "./Motion"
import { PixelAgent } from "./PixelAgent"
import { Signal } from "./Signal"

export type Phase = "pending" | "rejected" | "running" | "passed" | "undone"
type View = "task" | "diff" | "help"

const status = {
  pending: "等待审批",
  rejected: "已拒绝",
  running: "测试中",
  passed: "验收通过",
  undone: "已撤销",
}

// Only the example below runs in the browser. No shell, model or filesystem access.
const examples = [[0, 0], [20, 2], [21, 3]] as const

function checkPages(fixed: boolean) {
  return examples.map(([total, expected]) => {
    const actual = fixed ? Math.ceil(total / 10) : Math.floor(total / 10)
    return { total, expected, actual, pass: actual === expected }
  })
}

function Patch({ applied }: { applied: boolean }) {
  return (
    <div className="patch">
      <div className="patch-file">
        <Icon name="file" size={15} /> src/pagination.ts
        <span>{applied ? "已写入" : "建议修改"}</span>
      </div>
      <div className="patch-line"><span>8 −</span><s>return Math.<b>floor</b>(total / size)</s></div>
      <div className="patch-line"><span>8 +</span><strong>return Math.<b>ceil</b>(total / size)</strong></div>
    </div>
  )
}

export function Terminal() {
  const [phase, setPhase] = useState<Phase>("pending")
  const [view, setView] = useState<View>("task")
  const [message, setMessage] = useState("")
  const [run, setRun] = useState(0)
  const busy = phase === "running"
  const applied = busy || phase === "passed"
  const results = checkPages(applied)
  const failed = results.find(test => !test.pass)

  useEffect(() => {
    if (!busy) return
    const timer = window.setTimeout(() => setPhase("passed"), prefersReducedMotion() ? 0 : 1450)
    return () => window.clearTimeout(timer)
  }, [busy])

  function change(next: Phase) {
    setMessage("")
    setView("task")
    setPhase(next)
  }

  function execute(command: DemoCommand) {
    setMessage("")
    if (command === "/goal") {
      change("pending")
      setRun(n => n + 1)
    } else if (command === "/diff" || command === "/help") {
      setView(command === "/diff" ? "diff" : "help")
    } else if (command === "/undo" && applied) {
      change("undone")
    } else if (command === "/redo" && phase === "undone") {
      change("passed")
    } else {
      setMessage(command === "/undo" ? "没有可撤销的修改" : "没有可重做的修改")
    }
  }

  return (
    <>
      <Signal phase={phase} run={run} />
      <figure className="term" key={run} aria-label="Pylon 交互演示，修复分页测试">
        <PixelAgent key={phase} phase={phase} />
        <div className="term-bar">
          <span className="term-dots" aria-hidden="true"><i /><i /><i /></span>
          <span>pylon — ~/demo</span>
          <button type="button" className="term-replay" onClick={() => execute("/goal")} aria-label="重新播放">
            <Icon name="replay" size={14} /> 重播
          </button>
        </div>
        <div className="term-body">
          <div className="term-output" key={view}>
            {view === "help" ? (
              <>
                <div className="t-user">❯ /help</div>
                <p>这是浏览器内的交互演示，只处理示例命令。</p>
                <p>输入 / 打开菜单，用 ↑ ↓ 选择，按 Enter 运行。<br />按 Esc 关闭菜单。</p>
                <p>批准补丁后，用 /diff 查看改动，/undo 撤销，/redo 重做。</p>
              </>
            ) : view === "diff" ? (
              <>
                <div className="t-user">❯ /diff</div>
                {applied ? <Patch applied /> : <p>工作区没有改动。{phase === "pending" && "补丁仍在等待审批。"}</p>}
              </>
            ) : (
              <>
                <div className="t-user">❯ <span>/goal 修复分页测试 --gate bun test</span></div>
                <div className="test-log" key={phase}>
                  {busy ? <span className="test-running">正在验证分页边界…</span>
                    : failed ? <>× pageCount({failed.total}, 10) <span>期望 {failed.expected}，实际 {failed.actual}</span></>
                    : <>✓ {results.length} / {results.length} 测试通过</>}
                </div>
                {phase === "passed" ? (
                  <div className="test-results">
                    {results.map(test => <div key={test.total}>✓ pageCount({test.total}, 10) → {test.actual}</div>)}
                  </div>
                ) : <Patch applied={applied} />}
              </>
            )}
          </div>
          <div className="term-actions">
            {view !== "task" ? <button onClick={() => change(phase)}>← 返回演示</button>
              : phase === "pending" ? (
                <>
                  <span>应用补丁并重测？</span>
                  <button className="confirm" onClick={() => change("running")}>允许修改 <Icon name="enter" size={14} /></button>
                  <button onClick={() => change("rejected")}>拒绝</button>
                </>
              ) : busy ? <div className="test-progress" />
              : phase === "passed" ? (
                <>
                  <span>已修复分页计算</span>
                  <button onClick={() => execute("/diff")}>/diff</button>
                  <button onClick={() => execute("/undo")}>/undo</button>
                </>
              ) : phase === "undone" ? (
                <><span>已恢复修改前的代码</span><button onClick={() => execute("/redo")}>/redo</button></>
              ) : (
                <><span>已拒绝，文件未修改</span><button onClick={() => execute("/goal")}>重新尝试</button></>
              )}
          </div>
        </div>
        <DemoPrompt disabled={busy} onRun={execute} />
        <figcaption className="t-status">
          <span className="t-meter" data-busy={busy} aria-hidden="true"><i /><i /><i /><i /><i /></span>
          交互演示
          <span role="status">{message || status[phase]}</span>
        </figcaption>
      </figure>
    </>
  )
}
