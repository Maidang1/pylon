import { useState } from "react"
import { InstallCommand } from "../components/InstallCommand"
import { PylonMark } from "../components/Logo"
import { checkPages } from "./demo-data"
import { type ScreenProps } from "./story"

const commands = [
  ["/plugins", "Inspect or toggle installed plugins", "Plugins · 当前演示未加载插件"],
  ["/plan", "Plan [task] or implement the last approved plan", ""],
  ["/provider", "Inspect or select responses / anthropic", "Provider · responses"],
  ["/pr-walkthrough", "Generate an interactive walkthrough of a pull request", "Skill · 可视化审查 Pull Request"],
  ["/prototype", "Build a throwaway prototype to answer a design question", "Skill · 构建交互原型"],
] as const
const task = "/plan 修复分页计算错误，并补充测试"
const cases = checkPages(true)
const failure = checkPages(false).find(test => !test.pass)!

function Prompt({ text }: { text: string }) {
  return <div className="pt-prompt"><span>›</span> {text}<i /></div>
}

function Palette({ actions, frame }: ScreenProps) {
  const [detail, setDetail] = useState("")
  return <>
    <div className="pt-space" />
    {frame.time < 0.8 ? null : detail ? <button className="pt-row selected" onClick={() => setDetail("")}>‹ {detail}</button> :
      commands.map(([name, help, info], index) =>
        <button key={name} className={`pt-row ${index === Number(frame.time >= 2.5) ? "selected" : ""}`}
          onClick={() => {
            if (!info) return actions.jump("plan")
            actions.pause()
            setDetail(info)
          }}>
          <strong>{name}</strong><span>{help}</span>
        </button>)}
    <Prompt text={frame.time < 0.8 ? "" : frame.time < 1.2 ? "/" : frame.time < 3.2 ? "/p" : "/plan"} />
  </>
}

function Plan({ frame: { time }, actions }: ScreenProps) {
  return <>
    <div className="pt-query">› {task.slice(0, 6 + Math.floor((time - 4) * 23))}</div>
    <div className="pt-code pt-plan">
      {["定位 src/pagination.ts", "检查 21 条数据每 10 条分页的结果", "修复向下取整，运行边界测试"].map((line, i) =>
        time >= 4.9 + i * 0.4 && <div key={line}><em>0{i + 1}</em>　{line}</div>)}
    </div>
    <div className="pt-space" />
    {time >= 6 && <button className="pt-row selected" onClick={() => actions.jump("python")}>/plan implement　确认计划并开始执行 ↵</button>}
    <Prompt text={time >= 7 ? "/plan implement" : ""} />
  </>
}

function Execution({ frame: { time, chapter }, actions }: ScreenProps) {
  const agents = chapter.id === "agents"
  return <>
    <svg className="pt-branches" aria-hidden="true" viewBox="0 0 320 220">
      {[0, 1].map(i => {
        const progress = (time * 0.55 + i * 0.25) % 1
        return <g key={i} stroke={i ? "#81b6ff" : "#c2a4ff"}>
          <path id={i ? "pt-bottom" : "pt-top"} pathLength="1" d={`M5 110 H50 C150 110 110 ${i ? 208 : 12} 210 ${i ? 208 : 12} H318`} />
          <use href={i ? "#pt-bottom" : "#pt-top"} strokeDasharray=".09 .91" strokeDashoffset={-progress} />
        </g>
      })}
    </svg>
    <div className="pt-query">› {agents ? "并行检查实现和测试" : "在新会话中执行计划"}</div>
    <div className="pt-code">
      <em>python_repl</em>
      {agents ? <>
        <div>reports = <b>await</b> rlm.gather([</div>
        <div>　 <s>"分析分页实现"</s>, <s>"检查边界测试"</s></div>
        <div>])</div>
        {time >= 17 && <s>✓ 已汇总两份分析结果</s>}
      </> : <>
        <div>hits = search.rg(<s>"pageCount"</s>)</div>
        {time >= 9 && <div>code = fs.read(<s>"src/pagination.ts"</s>)</div>}
        {time >= 10 && <div>print(code.splitlines()[<b>7</b>])</div>}
        {time >= 11 && <div className="pt-result">return Math.floor(total / size)</div>}
      </>}
    </div>
    <div className="pt-space" />
    <button className="pt-link" onClick={() => actions.jump(agents ? "approval" : "agents")}>
      {agents ? "› /diff　查看修改" : "› /rlm　查看子任务"} →
    </button>
  </>
}

function Review({ frame, actions, rejected }: ScreenProps) {
  return <>
    <div className="pt-query"><b>Approval</b> · <span className="pt-edit">edit.replace · </span> src/pagination.ts</div>
    <div className="pt-patch">
      <div>− return Math.floor(total / size)</div>
      <div>+ return Math.ceil(total / size)</div>
    </div>
    <div className="pt-space" />
    {rejected ? <>
      <div>已拒绝，文件未修改</div>
      <button className="pt-row selected" onClick={() => actions.jump("approval")}>重新选择 ↵</button>
    </> : frame.applied ? <div className="pt-code">
      {frame.passed ? <>
        {cases.map(c => <div key={c.total}><s>✓</s> pageCount({c.total}, 10) → {c.actual}</div>)}
        <s>{cases.length} passed</s>
      </> : <em>› bun test …</em>}
    </div> : <>
      <div className="pt-fail">× pageCount({failure.total}, 10) → {failure.actual}　预期 {failure.expected}</div>
      <button className="pt-row selected" onClick={actions.approve}>1. 允许本次修改</button>
      <button className="pt-row" onClick={actions.approve}>2. 本会话自动允许编辑工作区文件</button>
      <button className="pt-row" onClick={actions.reject}>3. 拒绝本次修改</button>
    </>}
  </>
}

function History({ frame, actions }: ScreenProps) {
  return <>
    <div className="pt-query">› Conversation · 执行会话</div>
    <div className="pt-code">
      {frame.undone ? <em>已回到本轮开始之前</em> : <>
        <div>已修复分页计算，21 条数据分为 3 页。</div>
        <s>✓ {cases.length} passed</s>
      </>}
    </div>
    <div className="pt-space" />
    <button className="pt-row selected" onClick={() => actions.restore(frame.undone)}>
      {frame.undone ? "/redo　恢复这一轮" : "/undo　撤销这一轮"} ↵
    </button>
    <Prompt text={frame.undone ? "/redo" : "/undo"} />
  </>
}

export function TerminalScreen(props: ScreenProps) {
  const { frame: { chapter: { id }, time, undone }, actions } = props
  const plan = id === "plan"
  const vars = undone || time < 8.5 ? 0 : time < 9 ? 1 : time < 17 ? 2 : 3
  if (id === "outro") return <div className="pt-screen pt-end">
    <PylonMark size={54} /><strong>pylon</strong>
    <InstallCommand />
    <button className="pt-link" onClick={actions.replay}>↻ 重新播放</button>
  </div>
  return <div className="pt-screen" data-chapter={id}>
    <header><em>&gt;_</em> <span><strong>pylon</strong> ({id === "python" || id === "agents" ? "Running" : "Ready"})</span>
      <div>~/demo</div>
    </header>
    {id === "intro" ? <Palette {...props} /> : plan ? <Plan {...props} /> :
      id === "approval" ? <Review {...props} /> : id === "rewind" ? <History {...props} /> : <Execution {...props} />}
    <footer><strong>gpt-6-astra high</strong> <span>· ~/demo </span>· <b>{plan ? "Plan" : "Ask"} ⇧Tab</b>
      <span> · <b>Context {time < 4 || undone ? 100 : 96}% left</b> · <i>Standard</i></span> · py {vars}v
    </footer>
  </div>
}
