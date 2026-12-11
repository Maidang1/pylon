import { useLayoutEffect, useRef, useState, type KeyboardEvent } from "react"
import { stagger, useCountUp } from "./Motion"

/** A segmented control with a sliding indicator; arrow keys move between options. */
function Segmented<T extends string>({ options, value, onChange, label }: { options: { id: T; label: string }[]; value: T; onChange: (v: T) => void; label: string }) {
  const refs = useRef<(HTMLButtonElement | null)[]>([])
  const [pill, setPill] = useState({ left: 0, width: 0 })
  const at = options.findIndex((o) => o.id === value)

  useLayoutEffect(() => {
    const el = refs.current[at]
    if (el) setPill({ left: el.offsetLeft, width: el.offsetWidth })
  }, [at])

  const onKey = (e: KeyboardEvent) => {
    if (e.key !== "ArrowRight" && e.key !== "ArrowLeft") return
    e.preventDefault()
    const next = (at + (e.key === "ArrowRight" ? 1 : options.length - 1)) % options.length
    onChange(options[next]!.id)
    refs.current[next]?.focus()
  }

  return (
    <div className="seg" role="radiogroup" aria-label={label} onKeyDown={onKey}>
      <span className="seg-pill" style={{ transform: `translateX(${pill.left}px)`, width: pill.width }} aria-hidden="true" />
      {options.map((o, i) => (
        <button
          key={o.id}
          ref={(el) => {
            refs.current[i] = el
          }}
          type="button"
          role="radio"
          aria-checked={o.id === value}
          tabIndex={o.id === value ? 0 : -1}
          className="seg-opt"
          onClick={() => onChange(o.id)}
        >
          {o.label}
        </button>
      ))}
    </div>
  )
}

// ---------------------------------------------------------------- round trips

type Way = "tools" | "pylon"

const TOOL_CALLS = [
  ["grep(\"TODO\", \"zig\")", "37 条匹配结果"],
  ["read(\"zig/engine/agent/loop.zig\")", "整个文件"],
  ["read(\"zig/engine/kernel/bridge.zig\")", "整个文件"],
  ["read(\"zig/engine/kernel/tools.zig\")", "整个文件"],
  ["read(\"zig/engine/session/rewind.zig\")", "整个文件"],
  ["read(\"zig/engine/agent/rlm/scheduler.zig\")", "整个文件"],
  ["…再读 8 个文件", "每个都是整个文件"],
  ["汇总", "模型自己数"],
] as const

/** Illustrative: how often the model is called, and what lands in its context. */
export function RoundTrips() {
  const [way, setWay] = useState<Way>("tools")
  const trips = useCountUp(way === "tools" ? 15 : 1)
  return (
    <div className="demo">
      <div className="demo-head">
        <Segmented
          label="对比方式"
          value={way}
          onChange={setWay}
          options={[
            { id: "tools", label: "多工具调用" },
            { id: "pylon", label: "pylon" },
          ]}
        />
        <span className="demo-stat">
          模型往返 <strong className="mono">{trips}</strong> 次
        </span>
      </div>
      <ol key={way} className="trip-list">
        {way === "tools" ? (
          TOOL_CALLS.map(([call, back], i) => (
            <li key={call} style={stagger(i)}>
              <span className="trip-no mono">{String(i + 1).padStart(2, "0")}</span>
              <span className="mono">{call}</span>
              <span className="trip-back">→ {back}进上下文</span>
            </li>
          ))
        ) : (
          <>
            <li style={stagger(0)}>
              <span className="trip-no mono">01</span>
              <span className="mono">python_repl(cell)</span>
              <span className="trip-back">→ 只回传 print 出来的 14 行汇总</span>
            </li>
            <li style={stagger(1)} className="trip-note">
              搜索、循环、过滤都在内核里跑完，中间结果留在变量 <code>hits</code>、<code>by_file</code> 里，下一轮还能接着用。
            </li>
          </>
        )}
      </ol>
      <p className="demo-foot">示意：数字取自一次“统计各文件 TODO”的任务形态，不是基准测试。</p>
    </div>
  )
}

// ---------------------------------------------------------------- modes

type ModeId = "plan" | "ask" | "auto_edit" | "auto" | "full_access"

const MODES: { id: ModeId; sandbox: string; cell: string; inWs: string; outWs: string; escalate: string; note: string }[] = [
  { id: "plan", sandbox: "只读，仅 /tmp 可写", cell: "直接运行", inWs: "deny", outWs: "deny", escalate: "deny", note: "只读调研：先看清楚，再给出计划，等你切换模式。" },
  { id: "ask", sandbox: "工作区可写，.git 只读", cell: "直接运行", inWs: "ask", outWs: "ask", escalate: "ask", note: "默认模式：沙箱里随便跑，每个修改都给你看 diff，出沙箱要你点头。" },
  { id: "auto_edit", sandbox: "工作区可写，.git 只读", cell: "直接运行", inWs: "allow", outWs: "ask", escalate: "ask", note: "和 ask 一样，只是工作区内的修改不再问。" },
  { id: "auto", sandbox: "无", cell: "审查模型逐个批准", inWs: "allow", outWs: "allow", escalate: "allow", note: "没有沙箱；每个 cell 先给一个只看你原话的审查模型看，连拦 3 次转给你。" },
  { id: "full_access", sandbox: "无", cell: "直接运行", inWs: "allow", outWs: "allow", escalate: "allow", note: "没有沙箱，也没人拦。完全信任它的时候用。" },
]

const VERDICT_TEXT: Record<string, string> = { allow: "直接允许", ask: "问你", deny: "拒绝" }

export function ModeExplorer() {
  const [id, setId] = useState<ModeId>("ask")
  const m = MODES.find((x) => x.id === id)!
  const facts: [string, string, string | null][] = [
    ["内核 / sh.run 沙箱", m.sandbox, null],
    ["模型写的 cell", m.cell, null],
    ["写工作区", VERDICT_TEXT[m.inWs]!, m.inWs],
    ["写工作区外", VERDICT_TEXT[m.outWs]!, m.outWs],
    ["沙箱外命令", VERDICT_TEXT[m.escalate]!, m.escalate],
  ]
  return (
    <div className="demo">
      <div className="demo-head">
        <Segmented label="权限模式" value={id} onChange={setId} options={MODES.map((x) => ({ id: x.id, label: x.id }))} />
        <span className="demo-stat">
          终端里按 <kbd>Shift+Tab</kbd> 切换
        </span>
      </div>
      <div key={id} className="mode-body">
        <p className="mode-note" style={stagger(0)}>
          {m.note}
        </p>
        <dl className="mode-facts">
          {facts.map(([k, v, verdict], i) => (
            <div key={k} style={stagger(i + 1)}>
              <dt>{k}</dt>
              <dd>{verdict ? <span className={`verdict verdict-${verdict}`}>{v}</span> : v}</dd>
            </div>
          ))}
        </dl>
      </div>
    </div>
  )
}
