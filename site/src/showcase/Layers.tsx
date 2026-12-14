import type { Focus, ScreenProps } from "./story"

export function hasLayers({ frame: { chapter: { id } } }: ScreenProps) {
  return id === "python" || id === "agents" || id === "rewind"
}

export function Layer({ index, ...props }: ScreenProps & { index: number }) {
  const { actions, frame: { chapter, time, undone }, focus } = props
  const second = index === 1
  const kernel = chapter.id === "python"
  const history = chapter.id === "rewind"
  const key: Focus = kernel ? second ? "variables" : "kernel" : second ? "tests" : "implementation"
  const expanded = key === focus
  const finished = time >= (second ? 16.6 : 15.5)
  const title = history ? second ? "Workspace" : "Python vars" :
    kernel ? second ? "Variables" : "Python 3.12" : second ? "Agent 02" : "Agent 01"
  return <div className={`pt-layer ${second ? "pt-blue" : ""}`} data-layer="">
    <header>
      <span>⠿</span> {title}
      {!history && <button aria-label={expanded ? "返回全景" : `聚焦 ${title}`} onClick={() => actions.focus(key)}>{expanded ? "↙" : "↗"}</button>}
    </header>
    {history ? <>
      <div>{second ? "pagination.ts" : "kernel snapshot"}</div>
      <strong>{second ? undone ? "Math.floor" : "Math.ceil" : undone ? "0 variables" : "hits, code, reports"}</strong>
      <div className="pt-track"><i style={{ width: undone ? "12%" : "100%" }} /></div>
    </> : <button className="pt-layer-body" onClick={() => actions.focus(key)}>
      {kernel ? second ? <>
        <div>hits　 <strong>list[3]</strong></div>
        {time >= 9 && <div>code　 <strong>str</strong></div>}
        {expanded && <small>跨调用保留在会话中</small>}
      </> : <>
        <div>search.rg　→　<strong>hits</strong></div>
        {time >= 9 && <div>fs.read　 →　<strong>code</strong></div>}
        {expanded && <small>复用 code 读取第 8 行</small>}
      </> : <>
        <div>{second ? "检查边界测试" : "分析分页实现"}</div>
        <strong>{finished ? "✓ 完成" : "● 运行中"}</strong>
        {expanded && <small>{second ? "21 条记录应分成 3 页" : "Math.floor 丢失余数"}</small>}
      </>}
    </button>}
  </div>
}
