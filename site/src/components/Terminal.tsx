import { useEffect, useState, type ReactNode } from "react"
import { prefersReducedMotion, useInView } from "./Motion"

/**
 * A mock of the pylon TUI that plays one turn: the prompt is typed, the cell
 * appears line by line, the diff approval comes up and is accepted, the result
 * prints. Every row is laid out from the start (just invisible), so the card
 * never changes height while it plays.
 */

const PROMPT = "把自动压缩阈值调到 512 KB，然后跑一下 Zig 单测"

type Row = { node: ReactNode; wait: number }

const ROWS: Row[] = [
  { node: <span className="t-dim">▾ Python · 1 cell</span>, wait: 420 },
  {
    node: (
      <>
        <span className="t-kw">hits</span> = search.rg(<span className="t-str">"AUTO_COMPACT_BYTES ="</span>, <span className="t-str">"zig"</span>)
      </>
    ),
    wait: 160,
  },
  {
    node: (
      <>
        <span className="t-kw">path</span> = hits[<span className="t-num">0</span>][<span className="t-str">"match"</span>].split(<span className="t-str">":"</span>)[<span className="t-num">0</span>]
      </>
    ),
    wait: 160,
  },
  {
    node: (
      <>
        edit.replace(path, <span className="t-str">"400 * 1024"</span>, <span className="t-str">"512 * 1024"</span>)
      </>
    ),
    wait: 160,
  },
  {
    node: (
      <>
        <span className="t-kw">r</span> = sh.run(<span className="t-str">"zig build test"</span>, cwd=<span className="t-str">"zig"</span>)
      </>
    ),
    wait: 160,
  },
  {
    node: (
      <>
        print(r[<span className="t-str">"exit_code"</span>])
      </>
    ),
    wait: 160,
  },
  { node: " ", wait: 0 },
  { node: <span className="t-box">┌ 修改文件  zig/engine/agent/loop.zig</span>, wait: 600 },
  {
    node: (
      <>
        <span className="t-box">│</span> <span className="t-del">- pub const AUTO_COMPACT_BYTES = 400 * 1024;</span>
      </>
    ),
    wait: 90,
  },
  {
    node: (
      <>
        <span className="t-box">│</span> <span className="t-add">+ pub const AUTO_COMPACT_BYTES = 512 * 1024;</span>
      </>
    ),
    wait: 90,
  },
  { node: <span className="t-box">│</span>, wait: 0 },
]

/** The approval options, shown between ROWS and AFTER. */
const OPTIONS = ["允许", "本会话总是允许", "拒绝并说明原因"]

const AFTER: Row[] = [
  { node: <span className="t-box">└ v 分栏 · Esc 拒绝</span>, wait: 0 },
  { node: " ", wait: 0 },
  { node: <span className="t-add">✓ 已写入 zig/engine/agent/loop.zig</span>, wait: 900 },
  { node: <span>0</span>, wait: 700 },
]

type Phase = { typed: number; rows: number; options: boolean; approved: boolean; after: number; done: boolean }

const FINAL: Phase = { typed: PROMPT.length, rows: ROWS.length, options: true, approved: true, after: AFTER.length, done: true }
const START: Phase = { typed: 0, rows: 0, options: false, approved: false, after: 0, done: false }

export function Terminal() {
  const [ref, inView] = useInView<HTMLElement>("0px")
  const [p, setP] = useState<Phase>(START)
  const [run, setRun] = useState(0)

  useEffect(() => {
    if (!inView) return
    if (prefersReducedMotion()) {
      setP(FINAL)
      return
    }
    setP(START)
    const timers: number[] = []
    let t = 500
    const at = (ms: number, f: () => void) => timers.push(window.setTimeout(f, ms))
    for (let i = 1; i <= PROMPT.length; i++) {
      t += 45
      at(t, () => setP((s) => ({ ...s, typed: i })))
    }
    ROWS.forEach((r, i) => {
      t += r.wait
      at(t, () => setP((s) => ({ ...s, rows: i + 1 })))
    })
    t += 120
    at(t, () => setP((s) => ({ ...s, options: true })))
    t += 1100
    at(t, () => setP((s) => ({ ...s, approved: true })))
    AFTER.forEach((r, i) => {
      t += r.wait || 40
      at(t, () => setP((s) => ({ ...s, after: i + 1 })))
    })
    t += 400
    at(t, () => setP((s) => ({ ...s, done: true })))
    return () => timers.forEach(clearTimeout)
  }, [inView, run])

  const typing = p.typed < PROMPT.length

  return (
    <figure ref={ref} className="term" aria-label="pylon 终端界面示意：输入需求，模型写出一个 Python cell，用户批准文件修改，测试运行">
      <div className="term-bar">
        <span className="term-dots" aria-hidden="true">
          <i />
          <i />
          <i />
        </span>
        <span className="term-title">pylon — ~/proj</span>
        <button type="button" className="term-replay" onClick={() => setRun((n) => n + 1)} disabled={!p.done} aria-label="重新播放">
          ↻ 重播
        </button>
      </div>
      <pre className="term-body" aria-hidden="true">
        <span className="t-user">
          › {PROMPT.slice(0, p.typed)}
          {typing && p.typed > 0 ? <span className="t-caret" /> : null}
        </span>
        {"\n\n"}
        {ROWS.map((r, i) => (
          <span key={i} className={`t-row ${i < p.rows ? "on" : ""}`}>
            {r.node}
            {"\n"}
          </span>
        ))}
        {OPTIONS.map((o, i) => (
          <span key={o} className={`t-row ${p.options ? "on" : ""}`}>
            <span className="t-box">│</span>{" "}
            {i === 0 ? (
              <span className={`t-sel ${p.approved ? "t-picked" : ""}`}>
                ❯ 1. {o}
                {p.approved ? " ✓" : ""}
              </span>
            ) : (
              <span className={p.approved ? "t-dim" : ""}>
                {"  "}
                {i + 1}. {o}
              </span>
            )}
            {"\n"}
          </span>
        ))}
        {AFTER.map((r, i) => (
          <span key={i} className={`t-row ${(i === 0 ? p.options : i < p.after) ? "on" : ""}`}>
            {r.node}
            {"\n"}
          </span>
        ))}
        {"\n"}
        <span className={`t-row t-status ${p.done ? "on" : ""}`}>
          <span className="t-pill">ask</span> 沙箱 bwrap · 变量 hits path r · Shift+Tab 切换模式
        </span>
      </pre>
    </figure>
  )
}
