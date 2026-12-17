import { ProductShowcase } from "../showcase/ProductShowcase"
import { WorkflowList } from "./Workflows"
import { ModeExplorer, RoundTrips } from "../components/Demos"
import { Reveal, stagger } from "../components/Motion"
import { Icon } from "../components/Icon"
import { InstallCommand, installCommand } from "../components/InstallCommand"
import { Terminal } from "../components/Terminal"

const FEATURES: { tag: string; title: string; body: string; detail: string }[] = [
  {
    tag: "python_repl",
    title: "常驻 Python 内核",
    body: "每个会话一个 Python 3.12 async REPL，变量在多次调用之间保留。模型把中间结果放在变量里，不必反复读文件、反复塞进上下文。",
    detail: "每轮结束后用 dill 按变量快照；内核崩溃或 daemon 重启后自动恢复，恢复不了的变量会如实告诉模型。",
  },
  {
    tag: "Shift+Tab",
    title: "五档权限模式",
    body: "plan、ask、auto_edit、auto、full_access 五档，从只读调研到完全放开。所有有副作用的 host 调用都经过同一个权限门。",
    detail: "auto 保留工作区沙箱，越界动作交给独立审查模型。沙箱不可用时审查完整 Python cell，连续拦截三次后交给用户。",
  },
  {
    tag: "bwrap · Seatbelt",
    title: "系统级沙箱",
    body: "Linux 用 bubblewrap，macOS 用 sandbox-exec。默认断网，只有工作区和 /tmp 可写，工作区里的 .git 保持只读。",
    detail: "沙箱不可用时状态栏会提示。在需要审批的模式下，模型提交的 cell 交给用户或 auto 模式的审查模型。",
  },
  {
    tag: "edit.replace",
    title: "Diff 审批",
    body: "通过 SDK 写文件时，审批弹窗展示真实的 unified diff。可以允许、本会话总是允许，或者拒绝并写下原因交给模型。",
    detail: "审批期间文件被改过就拒绝写入；写入走临时文件 + rename，保留原权限。",
  },
  {
    tag: "/undo /redo /rewind",
    title: "撤销与重做",
    body: "撤销一轮时，对话、Python 变量和工作区文件一起回到这一轮开始之前。后悔了可以重做，也可以直接回到任意一轮。",
    detail: "文件快照存在独立的 shadow git 仓库里，永远不碰你自己的 .git。",
  },
  {
    tag: "rlm.gather",
    title: "子 Agent 与后台任务",
    body: "在 Python 里 await rlm.gather([...]) 并行派出子 Agent，每个都跑完整的 agent loop。sh.bg 启动后台命令，Ctrl+B 查看进度。",
    detail: "默认递归深度为 2，可以用 /rlm-max-depth 调整。/rlm 打开任务树，rlm.send 可向已有子任务追问。",
  },
  {
    tag: "pylond",
    title: "守护进程与会话隔离",
    body: "Zig 写的 pylond supervisor 持有本地 socket，把每个根会话放进独立的 worker 进程。会话、内核和运行中的任务继续留在后台，关掉终端不受影响。",
    detail: "一个 worker 崩溃不拖累其他会话；重启后按退避从 journal 与内核快照恢复，失败时报告真实原因。/sessions 接回旧会话，/detach 主动断开。",
  },
  {
    tag: "/refine",
    title: "把项目经验写成技能",
    body: "用 AGENTS.md 写下仓库约定，用 /skills 查找个人和项目技能。/refine 会根据当前会话提出修改，供你逐项审阅。",
    detail: "批准后，技能、记忆或提示模板会写到本地。下次在同一项目工作时，模型就能读到这些约定。",
  },
  {
    tag: "/compact",
    title: "上下文压缩",
    body: "daemon 按模型上下文窗口、输出预留和输入 token 用量决定自动压缩，也可以随时 /compact。压缩只动对话，Python 变量原样保留。",
    detail: "压缩是往会话文件里追加一条 entry，撤销跨过它时能拿回压缩前的完整上下文。",
  },
]

const COMMANDS: [string, string][] = [
  ["/goal", "给修复任务设回合预算，用 --gate 指定验收命令"],
  ["/loop · /schedule", "立即开始轮询，或指定时间运行。用 /schedule list 查看下次执行时间"],
  ["/diff · /review", "查看工作区变更，让模型审查实际差异"],
  ["/tree · /fork", "查看对话分支，从选定节点继续"],
  ["/config", "切换模型服务、设置端点和 API Key，/models 选择模型"],
  ["/attach · /attach-video", "给下一条消息附上图片，或用本机 ffmpeg 从录屏取帧"],
  ["/steer · /queue", "给正在执行的任务补充指示，或把下一项工作排入队列"],
  ["/btw", "另开旁路对话，追问结果只保留在当前连接"],
  ["/vars", "查看 Python 命名空间里的变量"],
  ["/undo · /redo", "撤销上一轮 / 重做"],
  ["/rewind", "选一轮，回到它开始之前"],
  ["/compact", "压缩之前的对话，保留变量"],
  ["/refine", "生成 Skills / Memory 修改提案"],
  ["/sessions", "列出、切换或新建会话"],
  ["/tasks · /rlm", "后台任务面板 / 子 Agent 树"],
  ["/clear", "开一个新会话，旧的留在 /sessions"],
  ["/detach", "断开 TUI，pylond 和内核继续运行"],
]

const KEYS: [string, string][] = [
  ["Shift+Tab", "切换权限模式"],
  ["Esc", "中断当前 turn（同时打断内核和 shell）"],
  ["Ctrl+O", "切换 Python 步骤的列表、代码和摘要视图"],
  ["Ctrl+T", "展开或折叠思考过程"],
  ["Ctrl+B", "后台任务与子 Agent 面板"],
  ["Shift+Enter", "输入框换行"],
  ["!", "进入 Shell 模式，直接跑你自己的命令"],
  ["Ctrl+V", "把剪贴板中的截图加入当前草稿"],
]

export function Features() {
  return (
    <>
      <ProductShowcase />
      <section className="hero" id="demo">
        <div className="hero-copy">
          <p className="hero-kicker" style={stagger(0)}>
            <Icon name="terminal" /> PTC-first 编程 Agent
          </p>
          <h2 style={stagger(1)}>
            在本地改代码，
            <br />
            用测试验收结果<span className="hero-caret" aria-hidden="true" />
          </h2>
          <p className="hero-lede" style={stagger(2)}>
            在终端或 ACP 编辑器里，交给 pylon 一个任务。它用常驻 Python 内核搜索代码、修改文件、运行测试；每个根会话在 <code>pylond</code> 的独立 worker 里运行，关掉终端也会继续。你可以逐项审批 diff，也可以用 <code>/goal</code> 让它跟进失败的测试。
          </p>
          <div className="hero-actions" style={stagger(3)}>
            <a className="primary" href="#start">快速开始 <Icon name="arrow" /></a>
            <a href="#workflows"><Icon name="book" /> 查看工作流</a>
          </div>
          <InstallCommand />
        </div>
        <Terminal />
      </section>

      <section className="section" id="workflows">
        <div className="section-heading">
          <h2>常用工作流</h2>
          <a href="#research/agent-parity">功能对照与取舍 <Icon name="arrow" size={16} /></a>
        </div>
        <WorkflowList />
      </section>

      <Reveal className="section">
        <h2>工具调用写成代码</h2>
        <p>
          模型通过 <code>python_repl</code> 调用工具。比如排查一个测试失败，可以在同一个 Python cell 里搜索调用点、
          读取匹配的文件，再打印相关代码。搜索结果保存在会话变量里，下一步可以直接接着分析。
        </p>
        <RoundTrips />
      </Reveal>

      <Reveal className="section">
        <h2>工具、权限与会话</h2>
        <div className="feature-grid">
          {FEATURES.map((f) => (
            <article key={f.title} className="feature-card">
              <span className="feature-tag">{f.tag}</span>
              <h3>{f.title}</h3>
              <p>{f.body}</p>
              <p className="feature-detail">{f.detail}</p>
            </article>
          ))}
        </div>
      </Reveal>

      <Reveal className="section">
        <h2>五档权限模式</h2>
        <p>
          沙箱管能碰到什么，审批管越界时谁来点头。模式按根会话生效，子 Agent 共享根会话的权限和审批队列。点一下看看每一档意味着什么：
        </p>
        <ModeExplorer />
      </Reveal>

      <Reveal className="section two-col">
        <div>
          <h2>TUI 常用命令</h2>
          <dl className="kv">
            {COMMANDS.map(([k, v]) => (
              <div key={k}>
                <dt className="mono">{k}</dt>
                <dd>{v}</dd>
              </div>
            ))}
          </dl>
        </div>
        <div>
          <h2>快捷键</h2>
          <dl className="kv">
            {KEYS.map(([k, v]) => (
              <div key={k}>
                <dt>
                  <kbd>{k}</kbd>
                </dt>
                <dd>{v}</dd>
              </div>
            ))}
          </dl>
        </div>
      </Reveal>

      <section className="section" id="start">
        <h2>在本地跑起来</h2>
        <p>
          在 macOS 或使用 glibc 的 Linux 上，通过 npm 安装对应架构的可执行文件。先确认终端能找到 <code>python3</code>，再进入项目目录运行：
        </p>
        <pre className="code"><code>{`${installCommand}
pylon-agent doctor
pylon-agent`}</code></pre>
        <p>
          首次打开 TUI，用 <code>/config</code> 配置模型，支持 Responses、Anthropic Messages、Chat Completions、Google 和 Bedrock 协议，
          再用 <code>/models</code> 选择模型。在 Git 仓库里可以先输入 <code>/diff</code> 查看当前改动，再用 <code>/review</code> 发起审查。
        </p>
        <p><a href="#tech/configuration">查看完整配置手册</a>，了解账号、MCP、任务预算和快捷键的配置位置、字段和实现流程。</p>
        <h3>从源码运行</h3>
        <p>要体验当前分支的功能，在源码仓库根目录使用 Bun 1.3.14+、Zig 0.17.1 和 Python 3.12。</p>
        <pre className="code">
          <code>{`bun install          # 安装依赖
bun run build:zig    # 构建原生 CLI、TUI 和 pylond
bun dev              # 启动 TUI`}</code>
        </pre>
      </section>
    </>
  )
}
