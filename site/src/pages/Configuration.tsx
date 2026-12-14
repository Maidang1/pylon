import { useEffect, useState } from "react"
import { Code } from "../components/Blog"
import { ChapterNav } from "../components/Reading"
import { configuration } from "../configuration/catalog"
import { sourceUrl } from "../configuration/types"

const groups = ["全部", "模型与请求", "工作区与扩展", "会话与终端", "任务编排", "控制器接入"]
const category = { models: groups[1], workspace: groups[2], sessions: groups[3], factory: groups[4], goals: groups[4], clients: groups[5] }

function initialQuery() {
  return new URLSearchParams(window.location.hash.split("?")[1] ?? "").get("q") ?? ""
}

export function Configuration() {
  const [query, setQuery] = useState(initialQuery)
  const [group, setGroup] = useState("全部")
  const [copied, setCopied] = useState("")
  const [copyError, setCopyError] = useState("")
  useEffect(() => {
    const update = () => { setQuery(initialQuery()); setGroup("全部") }
    window.addEventListener("hashchange", update)
    return () => window.removeEventListener("hashchange", update)
  }, [])
  const terms = query.trim().toLowerCase().split(/\s+/).filter(Boolean)
  const visible = configuration.filter(item => {
    const content = [item.title, item.purpose, item.location, item.activation, item.implementation, item.example,
      ...item.sources, ...item.fields.flatMap(f => [f.name, f.value, f.description])].join(" ").toLowerCase()
    return (group === "全部" || category[item.guide] === group) && terms.every(word => content.includes(word))
  })
  async function copy(id: string, example: string) {
    setCopyError("")
    setCopied("")
    try { await navigator.clipboard.writeText(example); setCopied(id) }
    catch { setCopyError("无法访问剪贴板，可以在代码块中选择并复制。") }
  }
  return <article className="wrap configuration-page">
    <header className="ep-head post-head">
      <a className="back-link" href="#tech">← 技术实现</a>
      <h1>功能配置与实现手册</h1>
      <p className="lede">查找字段、设置位置和生效时机。示例和流程按当前原生 CLI、TUI、daemon 与 Python SDK 的实现整理。</p>
      <p>先用 <code>pylon-agent doctor</code> 检查本机环境，再用 <code>/config</code> 或 <code>login</code> 配置模型。
        文件配置示例应合入标注的配置文件，并保留已有字段。带 <code>type</code> 和 <code>payload</code> 的 JSON 是原生 RPC 请求，在已选择会话的 <code>pylon-agent rpc</code> 中逐行发送。
        示例中的模型 ID、账号名和本机端口需要匹配自己的服务。</p>
      <p><a href="#tech/workflows/models">模型接入与选择</a> · <a href="#tech/reference">架构与固定上限</a> · <a href="#research/agent-parity">Prime 功能对照</a></p>
      <p className="muted">内容以当前工作区源码为准。源码链接打开 GitHub main，尚未同步到远端的改动请在本地查看同名文件。本文未执行真实账号授权、计费请求或轨迹上传。</p>
    </header>
    <section className="config-order" aria-label="配置作用范围">
      <h2>先确认设置属于哪一层</h2>
      <ol>
        <li><strong>用户默认</strong><span><code>config.json</code>、账号定义和凭据决定默认模型与工具注册。各功能有各自的保存文件。</span></li>
        <li><strong>项目资源</strong><span><code>.pylon/</code>、<code>.mcp.json</code> 和指令文件绑定工作区。模型凭据与自动路由从用户层读取。</span></li>
        <li><strong>本次启动</strong><span><code>--provider</code>、<code>--thinking</code> 等经 workspace.select 应用到当前根会话，不写回用户配置。</span></li>
        <li><strong>会话与请求</strong><span>深度、目标、队列、定时任务和自治预算保存或作用在各自会话、控制器或当前请求上。</span></li>
      </ol>
      <p>这些层的覆盖关系随功能而定。按键采用项目覆盖用户，模型路由采用用户 settings.json 覆盖 config.json，启动时的环境变量也不会自动传给已经运行的 daemon。</p>
    </section>
    <div className="parity-tools config-tools">
      <label>搜索字段或功能<input type="search" value={query} onChange={e => setQuery(e.target.value)} placeholder="例如 timeout_ms、MCP、models.json" /></label>
      <label>功能分类<select value={group} onChange={e => setGroup(e.target.value)}>{groups.map(name => <option key={name}>{name}</option>)}</select></label>
      <span aria-live="polite">{visible.length} 组配置 · {visible.reduce((sum, item) => sum + item.fields.length, 0)} 项说明</span>
      {(query || group !== "全部") && <button className="config-button" onClick={() => { setQuery(""); setGroup("全部") }}>清除筛选</button>}
    </div>
    <div className="doc-grid">
      <ChapterNav chapters={visible.map(item => ({ id: `config-${item.id}`, title: item.title }))} title="配置目录" />
      <div className="post-body">
        {visible.map(item => <section className="post-section config-section" key={item.id} id={`config-${item.id}`}>
          <h2>{item.title}</h2>
          <p>{item.purpose}</p>
          <dl className="config-location"><dt>配置位置</dt><dd>{item.location}</dd><dt>何时生效</dt><dd>{item.activation}</dd></dl>
          <div className="table-scroll"><table>
            <caption className="sr-only">{item.title}字段说明</caption>
            <thead><tr><th scope="col">字段或入口</th><th scope="col">默认与类型</th><th scope="col">含义与作用范围</th></tr></thead>
            <tbody>{item.fields.map(field => <tr key={field.name}><th scope="row"><code>{field.name}</code></th><td>{field.value}</td><td>{field.description}</td></tr>)}</tbody>
          </table></div>
          <div className="config-example-label"><h3>配置示例</h3><button className="config-button" onClick={() => copy(item.id, item.example)} aria-label={`复制${item.title}示例`}>{copied === item.id ? "已复制" : "复制示例"}</button></div>
          <Code>{item.example}</Code>
          <h3>实现流程</h3><p>{item.implementation}</p>
          <p><a href={`#tech/workflows/${item.guide}`}>查看操作步骤与完整实现 →</a></p>
          <details className="config-sources"><summary>源码与字段契约</summary><ul>{item.sources.map(path => <li key={path}><a href={sourceUrl(path)} target="_blank" rel="noreferrer"><code>{path}</code></a></li>)}</ul></details>
        </section>)}
        {visible.length === 0 && <p role="status">没有匹配的配置。可以改用字段名称，或清除分类筛选。</p>}
      </div>
    </div>
    <p className="config-copy-status" role="status">{copyError || (copied ? "示例已复制到剪贴板。" : "")}</p>
    <section className="section"><h2>按任务阅读实现</h2><p>会话恢复、权限审批、定时投递、内核任务与 worker 协议有独立的操作状态。完整命令、字段和边界在对应工作流中说明。</p>
      <ul className="config-guide-links">{[
        ["models", "模型、路由与用量"], ["workspace", "工作区、权限与扩展"], ["sessions", "会话、分支与终端"],
        ["goals", "目标、检查与定时任务"], ["factory", "子任务与 Factory"], ["clients", "脚本、编辑器与控制协议"],
      ].map(([slug, title]) => <li key={slug}><a href={`#tech/workflows/${slug}`}>{title}</a></li>)}</ul>
    </section>
  </article>
}
