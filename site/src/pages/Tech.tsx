import type { ReactNode } from "react"
import { ArchDiagram } from "../components/ArchDiagram"
import { WorkflowList } from "./Workflows"
import { sourceUrl } from "../configuration/types"

const SECTIONS = [
  ["overview", "进程结构"],
  ["workflows", "能力入口"],
  ["source", "源码地图"],
  ["configuration", "配置如何生效"],
  ["providers", "模型与连接"],
  ["loop", "Agent Loop"],
  ["hostcall", "一次 host call"],
  ["protocol", "协议与回放"],
  ["kernel", "Python 内核"],
  ["permission", "权限与沙箱"],
  ["persistence", "持久化"],
  ["undo", "撤销与重做"],
  ["rlm", "子 Agent"],
  ["limits", "预算与上限"],
  ["tests", "验证入口"],
] as const

const SOURCE: { paths: string[]; role: string }[] = [
  { paths: ["zig/cli_main.zig", "zig/clients/cli/main.zig", "zig/clients/cli/launch.zig"], role: "原生启动器、命令分派、单次启动参数，安装包从 embedded.zig 提取运行资产" },
  { paths: ["zig/tui_main.zig", "zig/clients/tui/main.zig", "zig/clients/tui/state/state.zig", "zig/clients/tui/view.zig"], role: "native OpenTUI 输入与渲染循环、客户端状态和面板，Zig 构建在 zig/build.zig 引入 opentui 模块" },
  { paths: ["zig/clients/cli/streaming.zig", "zig/clients/acp/acp.zig", "zig/clients/cli/rpc.zig", "zig/clients/rpc/prime.zig", "zig/clients/a2a/a2a.zig", "zig/clients/trace/trace.zig"], role: "headless、ACP、原生 NDJSON / 兼容 RPC、A2A 和本地 trace 查看入口" },
  { paths: ["zig/clients/shared/client.zig", "zig/clients/shared/paths.zig", "zig/clients/shared/private_daemon.zig"], role: "客户端连接、安装包或源码目录中的 daemon 路径，以及临时会话使用的私有 daemon" },
  { paths: ["zig/main.zig", "zig/daemon/main.zig", "zig/daemon/supervisor.zig", "zig/daemon/worker_link.zig"], role: "daemon 启停、home 锁、连接路由与 worker 监督；worker 认领根会话、崩溃后退避重启" },
  { paths: ["zig/daemon/server.zig", "zig/daemon/dispatch_turns.zig", "zig/daemon/dispatch_sessions.zig"], role: "worker 内的 Unix socket 服务、连接队列、回放和命令路由" },
  { paths: ["zig/engine/composition.zig", "zig/engine/runtime.zig"], role: "组装运行时，管理工作区资源、会话、调度器、MCP、配置和 TaskGroup" },
  { paths: ["zig/engine/session/session.zig", "zig/engine/session/turn_controller.zig", "zig/engine/session/task_control.zig"], role: "Session 聚合状态，TurnController 管理忙闲、取消、steering，task_control 协调目标和定时任务" },
  { paths: ["zig/engine/session/event_log.zig", "zig/engine/session/context_window.zig", "zig/engine/session/approval_gate.zig", "zig/engine/session/kernel.zig"], role: "分别管理日志与序号、模型上下文、根会话审批、内核接口，Session 对外协调这些组件" },
  { paths: ["zig/core/protocol/frames.zig", "zig/core/protocol/commands.zig", "zig/core/protocol/events.zig", "zig/core/protocol/spans.zig"], role: "NDJSON 信封、类型化命令与事件、turn / step / tool 的执行关联" },
  { paths: ["zig/engine/agent/loop.zig", "zig/engine/agent/model_io.zig", "zig/engine/agent/context_budget.zig", "zig/engine/agent/compaction.zig"], role: "模型循环、请求与流式输出、token 预算、自动和手动压缩" },
  { paths: ["zig/engine/agent/long_tasks.zig", "zig/engine/agent/quality_gate.zig", "zig/engine/agent/cron.zig", "zig/engine/agent/autonomous.zig"], role: "持久目标、验收命令、定时与 heartbeat，以及单轮自主执行预算" },
  { paths: ["zig/engine/agent/steering.zig", "zig/engine/agent/consult.zig", "zig/clients/tui/state/queued.zig"], role: "回合内指引、后续消息队列、旁问及其客户端入口" },
  { paths: ["zig/core/provider_auth.zig", "zig/core/provider_transport.zig", "zig/engine/llm/responses.zig", "zig/engine/llm/context_limits.zig"], role: "provider 协议与凭据、云端传输、统一流式请求入口、模型预算默认值" },
  { paths: ["zig/engine/llm/anthropic.zig", "zig/engine/llm/chat_completions.zig", "zig/engine/llm/google.zig", "zig/engine/llm/bedrock.zig", "zig/engine/llm/mistral.zig"], role: "Messages、Chat Completions、Gemini、Bedrock 适配，以及 Mistral 特有请求处理" },
  { paths: ["zig/engine/agent/model_routing.zig", "zig/engine/llm/failover.zig", "zig/engine/llm/codex_websocket.zig"], role: "图片与辅助模型路由、显式备用 profile、Codex WebSocket 传输" },
  { paths: ["zig/engine/kernel/bridge.zig", "zig/engine/kernel/tools.zig", "zig/core/process.zig", "zig/core/diff.zig"], role: "Python 子进程与 RPC、host tool 分派、进程组超时与输出收集、unified diff" },
  { paths: ["zig/engine/policy/policy.zig", "zig/engine/policy/sandbox/sandbox.zig", "zig/engine/agent/reviewer.zig"], role: "Policy.check(Query)、规范化路径、OS 沙箱配置、auto 审查模型" },
  { paths: ["zig/engine/mcp/config.zig", "zig/engine/mcp/registry.zig", "zig/engine/mcp/discovery.zig", "zig/engine/mcp/acp.zig"], role: "MCP 配置与信任、工作区注册表和会话覆盖、工具发现、ACP 注入的连接" },
  { paths: ["zig/engine/extensibility/harness/harness.zig", "zig/engine/extensibility/harness/skills.zig", "zig/engine/extensibility/hooks/tool_use.zig", "zig/core/resource_settings.zig"], role: "AGENTS.md / Memory / Skills、工具前后 hooks、用户与项目资源启停" },
  { paths: ["zig/engine/session/journal.zig", "zig/engine/session/store.zig", "zig/engine/session/manager.zig", "zig/engine/session/ownership.zig", "zig/engine/session/archive.zig"], role: "树形 JSONL、目录与索引、会话加载与根会话认领、导入导出" },
  { paths: ["zig/engine/session/rewind.zig", "zig/engine/session/shadow_git.zig", "python/ptc_worker/rewind.py"], role: "撤销 / 重做、pending 恢复、文件快照及写入归属记录" },
  { paths: ["zig/engine/agent/rlm/scheduler.zig", "zig/engine/agent/rlm/child_options.zig", "python/ptc_worker/sdk/rlm.py"], role: "子会话并发、委派参数、模型继承、Python handles 与汇合 API" },
  { paths: ["python/ptc_worker/runtime.py", "python/ptc_worker/rpc.py", "python/ptc_worker/state.py", "python/ptc_worker/sdk/factory.py", "python/ptc_worker/sdk/factory_machine.py"], role: "Python 3.12 async REPL、RPC、dill 快照、Factory 任务图与运行控制" },
]

const CONFIG: [string, string, string, string][] = [
  ["位置与进程", "PYLON_HOME / PYLON_SOCK / --cwd / --daemon-socket", "默认 ~/.pylon 和其中的 pylond.sock。--cwd 选择工作区，socket 选择连接的 daemon。", "zig/clients/shared/paths.zig"],
  ["临时与独立会话", "--no-session / --session-dir", "--no-session 使用临时状态与私有 daemon。--session-dir 使用指定会话目录及其中的 socket，两者互斥。", "zig/clients/cli/launch.zig"],
  ["启动覆盖", "--provider / --model / --api-key / --thinking", "随连接的 launch options 传给 daemon，在会话请求中生效，不写入 config.json 或会话 header。", "zig/core/protocol/launch.zig"],
  ["持久模型默认值", "config.json · provider / base_url / model / reasoning_effort / subagent_model", "daemon 先取 provider 环境默认值，再读已保存配置。config.set 默认持久化，session_only=true 只调整目标会话。", "zig/engine/runtime.zig"],
  ["登录与自定义 provider", "providers.json / provider-auth.json", "前者定义 provider profiles，后者保存所选登录与凭据。请求由 providerSettings / Store.resolve 选择，显式启动参数再覆盖对应字段。", "zig/core/provider_auth.zig"],
  ["资源与提示词", "resources.json / .pylon/resources.json / --skill / --no-context-files", "资源启停按用户或项目作用域保存。启动参数可补充 skill、模板、system prompt，或关闭本次上下文文件加载。", "zig/core/resource_settings.zig"],
  ["上下文预算", "PYLON_CONTEXT_WINDOW / PYLON_MAX_OUTPUT_TOKENS / PYLON_AUTO_COMPACT_TOKENS", "从 daemon 启动环境读取。共同决定本地压缩阈值，预算公式见下方。", "zig/engine/llm/context_limits.zig"],
  ["委派深度", "RLM_MAX_DEPTH / config.json 的 rlm_max_depth / /rlm-max-depth", "新根会话按全局保存值、环境值、默认 2 选择。会话命令可覆盖，--global 同时保存后续默认值，子会话创建时继承。", "zig/engine/session/session.zig"],
  ["沙箱", "PYLON_SANDBOX=off / mode.set", "前者在 daemon 启动时关闭沙箱探测，后者设置会话权限模式。模式决定请求的沙箱 profile，平台探测决定是否可用。", "zig/engine/policy/sandbox/sandbox.zig"],
]

const LIMITS: [string, string, string, string][] = [
  ["自动压缩阈值", "token 预算", "由窗口、输出预留和环境覆盖计算。AUTO_COMPACT_BYTES 的 400 KiB 仅保留为旧客户端 / trace 参考值。", "zig/engine/llm/context_limits.zig"],
  ["MAX_TOOL_OUTPUT", "24 KiB + 提示", "模型可见的工具输出按 24 KiB 预算保留头尾，再附截断与恢复提示，最终字符串可略大于预算。", "zig/engine/agent/loop.zig"],
  ["MAX_STREAM_BYTES / MAX_OVERFLOW_BYTES", "16 KiB / 2 MiB", "每个 cell 每路 Python 输出的流式部分与溢出保留量。溢出可从 _last_overflow_output 读取。", "python/ptc_worker/runtime.py"],
  ["MAX_CHILD_OUTPUT_BYTES", "16 KiB", "每个 cell 收集的子进程原始输出上限。", "zig/engine/kernel/bridge.zig"],
  ["MAX_HOST_CALLS", "16", "每个内核同时处理的 host call 数。", "zig/engine/kernel/bridge.zig"],
  ["MAX_PARALLEL_SUBAGENTS", "4", "同一 daemon 调度器中的运行名额。spawn_many 的提交并发参数不会增加该上限。", "zig/engine/agent/rlm/scheduler.zig"],
  ["MAX_SUBAGENT_RESULT_BYTES", "16 KiB + 提示", "子 Agent 返回文本按头尾裁剪，历史仍可通过 rlm.messages 查询。", "zig/engine/agent/rlm/scheduler.zig"],
  ["MAX_REVIEW_BLOCKS", "3", "auto 连续拦截到达此数后，后续需审查动作交给用户。允许后重置。", "zig/engine/policy/policy.zig"],
  ["审查输入", "动作 16 KiB", "command 或 diff 超限转人工。最多 6 条用户消息，每条最多 2,000 字节，超出条数保留首条和最近 5 条。", "zig/engine/agent/reviewer.zig"],
  ["MAX_QUEUE_BYTES", "64 MiB", "每个客户端发送积压上限，超出后断开该连接。", "zig/daemon/server.zig"],
  ["内核快照", "16 MiB / 256 MiB", "单变量 / 单次快照预算，无法序列化或超限的变量写入 skipped。", "python/ptc_worker/state.py"],
  ["KEEP_KERNEL_TURNS / KEEP_FILE_TURNS", "20 / 50", "分别保留当前路径和整棵树最近 turn 的窗口，并保留 redo 链需要的快照，总数可能更多。", "zig/engine/session/rewind.zig"],
  ["首次文件快照", "20,000 文件 / 1 GiB", "首次扫描超过限制时关闭该工作区的文件快照，并报告原因。", "zig/engine/session/shadow_git.zig"],
  ["MAX_SNAPSHOT_FILE_BYTES", "50 MiB", "超限文件加入 shadow 仓库的 info/exclude。", "zig/engine/session/shadow_git.zig"],
  ["MCP timeout_ms", "默认 120,000 ms", "配置值夹在 1,000–1,800,000 ms，按调用预算执行。", "zig/engine/mcp/config.zig"],
  ["MCP MAX_RESULT_BYTES", "8 MiB", "MCP 工具原始结果上限，与模型可见工具输出预算分开。", "zig/engine/mcp/client.zig"],
  ["Goal 默认预算", "8 轮 / 100,000 tokens / 1,800 秒", "max_turns、max_tokens、max_seconds 可修改。gate 默认最多 3 次，每次 120 秒。", "zig/engine/agent/long_tasks.zig"],
]

function scrollTo(id: string) {
  const smooth = !window.matchMedia("(prefers-reduced-motion: reduce)").matches
  document.getElementById(id)?.scrollIntoView({ behavior: smooth ? "smooth" : "auto", block: "start" })
}

function Section({ id, eyebrow, title, children }: { id: string; eyebrow: string; title: string; children: ReactNode }) {
  return <section id={id} className="doc-section">
    <p className="eyebrow">{eyebrow}</p>
    <h2>{title}</h2>
    {children}
  </section>
}

function Code({ children }: { children: string }) {
  return <pre className="code"><code>{children}</code></pre>
}

function Sources({ paths }: { paths: string[] }) {
  return <details>
    <summary>核对源码</summary>
    <ul className="bullets">{paths.map(path => <li key={path}><a href={sourceUrl(path)} target="_blank" rel="noreferrer"><code>{path}</code></a></li>)}</ul>
  </details>
}

export function Tech() {
  return (
    <div className="wrap doc">
      <header className="doc-head">
        <a className="back-link" href="#tech">← 技术实现</a>
        <p className="eyebrow">技术速查</p>
        <h1>pylon 是怎么搭起来的</h1>
        <p className="lede">
          原生 Zig CLI 和 OpenTUI 客户端连接 <code>pylond</code> 的 supervisor，由它把连接路由到各个 worker 进程。
          每个根会话在自己的 worker 里运行 engine，管理会话、模型请求、审批与持久化；会话需要执行代码时再惰性启动一个 Python 3.12 常驻内核。
          Host SDK 通过 RPC 调用所在 worker 的引擎，Python 自身的文件与子进程操作受当前 OS 沙箱约束。
          安装后的命令不依赖 Bun，TypeScript 用于开发测试、构建工具与本站。
        </p>
        <p>下面按当前仓库实现解释入口、状态归属和失败边界。参数逐项说明见<a href="#tech/configuration">配置字典</a>。</p>
        <p className="muted">源码链接指向 GitHub main，尚未同步的本地改动请查看工作区同名文件。</p>
      </header>

      <div className="doc-grid">
        <nav className="toc" aria-label="本页目录">
          <p className="toc-title">本页目录</p>
          <ol>{SECTIONS.map(([id, label]) => <li key={id}><button type="button" onClick={() => scrollTo(id)}>{label}</button></li>)}</ol>
        </nav>
        <div className="doc-body">
          <Section id="overview" eyebrow="01 · 总览" title="进程结构">
            <ArchDiagram />
            <ul className="bullets">
              <li><strong>客户端</strong>由 Zig 0.17.1 构建。<code>zig/cli_main.zig</code> 分派 CLI、headless、ACP、RPC、A2A 与 trace 命令，<code>zig/tui_main.zig</code> 启动 native OpenTUI。TUI 保存显示状态，daemon 持有执行与会话状态。</li>
              <li><strong>supervisor</strong>是 <code>pylond</code> 主进程，持有 home 锁、PID 文件并监听 <code>$PYLON_HOME/pylond.sock</code>。它不运行 agent 循环，也不调用模型，只把客户端连接路由到对应的 worker，并在跨根会话操作时转发请求。</li>
              <li><strong>worker</strong>与 supervisor 是同一个二进制，以 <code>--worker-socket</code> 启动。每个客户端打开的根会话在自己的 worker 中运行完整的 <code>Runtime</code> 与 <code>DaemonServer</code>；子 Agent 仍在所属根会话的 worker 内以线程运行。</li>
              <li><strong>故障与恢复</strong>由 supervisor 监督。一个 worker 崩溃不影响其他根会话；它负责的根会话按 1、2、4、8、16 秒退避重启，从 journal 和内核快照恢复，附着的客户端收到真实退出原因并自动重新打开。supervisor 退出时 worker 随之退出，空闲 worker 5 分钟后正常退出。</li>
              <li><strong>共享状态</strong>中的 <code>sessions/index.json</code> 与 <code>config.json</code> 在文件锁内重新读取和改写，跨根会话消息与调度操作交给 owner worker。所有客户端仍连接同一个 socket，协议保持不变。</li>
              <li><strong>Python 内核</strong>是 worker 的子进程，每个会话一个，使用独立进程组、持久命名空间和 async REPL。bridge 实际启动 PATH 中的 <code>python3</code>，开发环境应配置为项目要求的 Python 3.12，并安装快照所需的 dill。崩溃后的下一次执行会重启内核并报告状态。</li>
              <li><strong>线程与退出</strong>由 TaskGroup 追踪连接 reader / writer、回合与 host call 等工作。广播先入队。关闭时停止接入与客户端，取消会话、后台任务和 MCP，停止内核，等待线程结束后释放资源。</li>
            </ul>
            <h3>会话内部如何分工</h3>
            <p><code>Session</code> 组合 <code>TurnController</code>、<code>EventLog</code>、<code>ContextWindow</code>、<code>ApprovalGate</code> 和 <code>Kernel</code>。它们分别管理回合互斥与取消、日志序号、模型上下文、根会话审批和内核生命周期。工作区级 Harness、ShadowGit 与 MCP 由 worker 内的 Runtime 管理。每个根会话树只有一个写入者，加载会话前先向 supervisor 认领。</p>
          </Section>

          <Section id="workflows" eyebrow="02 · 能力入口" title="从操作走到实现">
            <p>六篇工作流按用户操作串起配置、执行步骤和源码。配置字典集中说明默认值、作用域与参数关系。</p>
            <WorkflowList />
            <p><a href="#tech/configuration">阅读配置字典 →</a></p>
          </Section>

          <Section id="source" eyebrow="03 · 代码" title="源码地图">
            <p>以下路径均从仓库根目录开始。客户端位于 <code>zig/clients/</code>，daemon 位于 <code>zig/daemon/</code>，执行逻辑位于 <code>zig/engine/</code>，公共协议与 I/O 位于 <code>zig/core/</code>。</p>
            <div className="table-scroll"><table className="data">
              <thead><tr><th>路径</th><th>职责</th></tr></thead>
              <tbody>{SOURCE.map(s => <tr key={s.paths[0]}><td>{s.paths.map(path => <div key={path}><a href={sourceUrl(path)}><code>{path}</code></a></div>)}</td><td>{s.role}</td></tr>)}</tbody>
            </table></div>
          </Section>

          <Section id="configuration" eyebrow="04 · 配置" title="配置如何生效">
            <p>先区分 daemon 启动环境、用户持久配置、项目资源和会话覆盖。每个子系统读取自己的配置，不能用一条全局覆盖顺序概括所有参数。修改 shell 环境不会改变已经运行的 daemon 环境。</p>
            <div className="table-scroll"><table className="data">
              <thead><tr><th>用途</th><th>配置入口</th><th>作用域与关系</th></tr></thead>
              <tbody>{CONFIG.map(([name, entry, description, source]) => <tr key={name}><td>{name}</td><td><code>{entry}</code></td><td>{description}<div><a href={sourceUrl(source)}><code>{source}</code></a></div></td></tr>)}</tbody>
            </table></div>
            <Code>{`# 本次启动选择模型与推理级别，保留已有用户配置
pylon-agent --provider anthropic --model claude-sonnet-4-6 --thinking high

# 查看本地已配置的 provider 与运行环境
pylon-agent auth list
pylon-agent doctor`}</Code>
            <p><code>--thinking</code> 映射到请求的 <code>reasoning_effort</code>，可接受值还受 provider 和具体模型能力约束。<code>subagent_model</code> 是子 Agent 与压缩辅助模型的默认选择，显式子任务 model 或会话覆盖会影响最终请求。完整字段和示例见<a href="#tech/configuration">配置字典</a>。</p>
          </Section>

          <Section id="providers" eyebrow="05 · providers / MCP" title="模型与连接">
            <h3>模型 provider</h3>
            <p><code>provider_auth.Protocol</code> 定义 <code>responses</code>、<code>anthropic</code>、<code>chat_completions</code>、<code>google</code>、<code>bedrock</code> 五种协议。对应适配器处理请求、流式内容、工具调用与用量。Mistral 使用 Chat Completions 的专门处理，Azure、Vertex 与 Codex 登录由 profile 和传输逻辑接入。</p>
            <p><code>/provider</code>、<code>/models</code>、<code>/effort</code>、<code>/login</code> 和 CLI 的 <code>auth</code> 提供配置入口。<code>providers.json</code> 定义连接，<code>provider-auth.json</code> 保存登录状态。Responses 的普通请求使用 <code>store:false</code>，上下文历史由本地会话提供。Codex 另有 HTTP / WebSocket 传输选择。</p>
            <p>图片与辅助模型路由读取用户目录的 <code>config.json</code>，再读取 <code>settings.json</code> 中的 <code>imageModel</code>、<code>auxiliaryModel</code>、<code>allowedModels</code> 和 <code>images.blockImages</code>。<code>retry.failover</code> 默认关闭，启用后按显式 profiles 为同名模型选择备用连接，已看到工具调用的失败不会自动重试该请求。</p>
            <h3>MCP 从发现到调用</h3>
            <p>工作区注册表加载用户 <code>config.json</code> 中的 <code>mcpServers</code>、项目 <code>.mcp.json</code> 和已启用插件的 MCP 定义。会话还可以挂载 ACP 提供的服务器。支持 stdio 与 HTTP 传输，项目服务器在信任确认前保持 untrusted，启动信任与每次工具调用审批分别处理。</p>
            <Code>{`mcp.servers()
mcp.tools("server_name")
mcp.describe("server_name", "tool_name")
await mcp.call("server_name", "tool_name", {"query": "example"})`}</Code>
            <p>调用经过 SDK、host tool 和 MCP registry，随后由 daemon 驱动外部服务器。MCP 服务器运行在 Python 沙箱之外。工具的 <code>readOnlyHint</code>、服务器 <code>always_allow</code>、会话授权和权限模式共同参与判定。<code>timeout_ms</code> 控制调用预算，<code>enabled_tools</code> / <code>disabled_tools</code> 控制工具可用范围。</p>
            <p>模型配置细节见<a href="#tech/workflows/models">模型与上下文工作流</a>，资源与扩展见<a href="#tech/workflows/workspace">工作区工作流</a>。</p>
            <Sources paths={["zig/core/provider_auth.zig", "zig/core/provider_transport.zig", "zig/engine/llm/responses.zig", "zig/engine/llm/failover.zig", "zig/engine/agent/model_routing.zig", "zig/engine/mcp/config.zig", "zig/engine/mcp/registry.zig", "python/ptc_worker/sdk/mcp.py"]} />
          </Section>

          <Section id="loop" eyebrow="06 · agent/loop.zig" title="一次模型回合">
            <Code>{`TUI / CLI / ACP / RPC
  → prompt.submit
  → daemon/dispatch_turns.zig
  → Session.tryBeginPrompt → TurnController
  → agent/loop.zig · runSubmittedThread
  → modelLoop → modelStep → provider adapter
  → executeCall → CellExecutor → Kernel.execWithMedia
  → Python exec_result → 工具结果 → 下一次模型请求
  → 回合结果、用量、快照与客户端事件`}</Code>
            <ol className="numbered">
              <li>申请会话执行槽，建立 turn 与文件 / 内核检查点，处理用户提示和 hooks，再追加用户历史与事件。</li>
              <li>请求前由 <code>context_budget.shouldCompact</code> 判断 token 预算。已有 provider 输入用量作为前缀测量值，只估计之后新增内容。</li>
              <li>组装项目指令、Memory、Skills / Agents / MCP 索引和权限说明。同一压缩窗口冻结前缀，变化以尾部通知进入上下文。</li>
              <li>流式文本、推理与用量推送给客户端，provider 原生内容和可移植历史由对应适配器保存。</li>
              <li>先记录工具调用，再逐个处理本步调用。<code>python_repl</code> 经工具 hooks 和 cell 权限门进入内核，结果写回模型历史。取消或预算耗尽时，为未执行调用写入对应结果。</li>
              <li>根据回答、工具调用、provider continuation、失败或中断推进循环。启用 goal、autonomous 或验收 gate 时，还要满足相应预算和验收状态，最终文字本身不代表验收通过。</li>
            </ol>
            <h3>中断与回合互斥</h3>
            <p><code>stream.interrupt</code> 触发 TurnController 的模型与 shell 取消令牌，内核接收 SIGINT 和带 exec id 的 interrupt 帧，进行中的 host call、审批等待及前台子任务随之取消。<code>Session.tryBegin</code> / <code>tryBeginPrompt</code> 限制同一会话同时执行的主操作。回合中的新消息由 steering / follow-up 队列处理。</p>
            <Sources paths={["zig/daemon/dispatch_turns.zig", "zig/engine/agent/loop.zig", "zig/engine/session/turn_controller.zig", "zig/engine/agent/steering.zig", "zig/engine/agent/context_budget.zig"]} />
          </Section>

          <Section id="hostcall" eyebrow="07 · kernel / SDK" title="一次 host call 的路径">
            <p>以 ask 模式的 <code>edit.replace(path, old, new)</code> 为例，假定当前 Python cell 已通过权限门。</p>
            <ol className="numbered">
              <li><code>python/ptc_worker/sdk/edit.py</code> 调用 <code>host_call_sync("edit.replace", ...)</code>，发送 host_call，等待 host_result。</li>
              <li><code>PtcBridge</code> 接收请求并分配 host call 工作线程，<code>tools.dispatch</code> 进入 PreToolUse / PostToolUse 管线。</li>
              <li><code>editReplace</code> 解析并规范化路径，检查委派的 <code>owned_paths</code>、匹配文本与替换次数，生成 diff。</li>
              <li><code>ApprovalGate.requestApproval</code> 调用 <code>Policy.check(Query)</code>。Query 包含 effect、inside、protected、sandboxed、escalate 等事实。需要用户时向根会话客户端发出 <code>approval.request</code>。</li>
              <li>收到 <code>approval.resolve</code> 后，拒绝理由回到 Python。允许时重新比较审批前后的文件内容，发生变化就要求重新读取，否则以临时文件与 rename 写入，并记录文件写入证据。</li>
              <li><code>host_result</code> 让 SDK 返回或抛出 HostCallError。cell 完成后发出 <code>exec_result</code>，daemon 格式化、裁剪后作为工具结果交回模型。</li>
            </ol>
            <p>新的 <code>await edit(path, old_str, new_str)</code> 入口还要求先通过 <code>fs.read</code> 或已记录的文件读取取得当前版本，并检查 mtime 与大小。同步 <code>edit.replace</code> 仍然可用。</p>
            <Sources paths={["python/ptc_worker/sdk/edit.py", "python/ptc_worker/rpc.py", "zig/engine/kernel/bridge.zig", "zig/engine/kernel/tools.zig", "zig/engine/session/approval_gate.zig"]} />
          </Section>

          <Section id="protocol" eyebrow="08 · core/protocol" title="协议与回放">
            <p>本地客户端与 <code>pylond</code> supervisor 使用 Unix socket 上的 NDJSON，信封为 <code>{"{type, session_id, seq, payload}"}</code>。supervisor 对客户端保持同一个连接：客户端打开属于其他 worker 的根会话时，它把连接换绑到 owner worker；只顺带访问其他根会话的命令则由 supervisor 转发。会话事件序号递增，持久事件关联 journal entry id，直接回复使用 <code>seq: 0</code>。worker 与 Python 也使用 NDJSON，但采用 exec、host_call 等内核专用帧格式。ACP、兼容 RPC 和 A2A 在各自适配层转换协议。</p>
            <div className="split">
              <div><h3>客户端命令</h3><Code>{`session.create / session.attach / session.list
session.undo / session.redo / turn.list
prompt.submit / stream.interrupt
approval.resolve / mode.set
compact.run / refine.run / refine.apply
config.get / config.set / config.models.list
goal.set / loop.add / factory.control
vars.request / bg.list / bg.kill`}</Code></div>
              <div><h3>daemon 事件</h3><Code>{`session.attached → 历史回放 → session.snapshot
user.message / prompt.queue_state
llm.text_delta / llm.text_done / llm.usage
ptc.exec_start / ptc.stdout_delta / ptc.exec_end
ptc.kernel_started
approval.request / approval.resolved
rlm.tree_update / rlm.child_event
session.restore_result / system.notice`}</Code></div>
            </div>
            <p>Attach 时在 EventLog 锁内登记订阅并捕获回放边界，把 replay job 放入客户端 writer 队列。writer 分批读取历史，同一连接的实时帧排在回放之后。随后补充快照、消息队列、待审批和任务状态。待审批请求不作为旧弹窗回放，尚未解决的审批单独补发。</p>
            <Sources paths={["zig/daemon/server.zig", "zig/core/protocol/commands.zig", "zig/core/protocol/events.zig", "zig/engine/session/event_log.zig"]} />
          </Section>

          <Section id="kernel" eyebrow="09 · python/ptc_worker" title="Python 内核">
            <ul className="bullets">
              <li><strong>持久命名空间</strong>支持跨 cell 变量和顶层 await。同步 SDK 等待 RPC，async SDK 可以在一个 cell 中组织并发调用。</li>
              <li><strong>协议管道</strong>启动时复制到私有 fd，stdin 指向 <code>/dev/null</code>，原始 stdout 重定向到 stderr，避免用户代码或子进程破坏 RPC 帧。</li>
              <li><strong>输出</strong>Python stdout / stderr 分路限额，超限内容有界保留在 <code>_last_overflow_output</code>。原始子进程输出由 bridge 收集为 <code>subprocess_output</code>。</li>
              <li><strong>执行边界</strong><code>fs</code>、<code>edit</code>、<code>sh.run</code>、<code>mcp</code> 等 Host SDK 请求由 daemon 处理。Python <code>open</code> 与 subprocess 也可在内核中执行，<code>sh.start</code> 经 host 批准后在内核启动交互 shell，它们遵守内核进程的沙箱 profile。</li>
              <li><strong>恢复</strong>变量快照只恢复成功保存的对象。dill 缺失、变量跳过、快照被裁剪或内核重启失败都会影响可恢复状态，不能依靠重新执行历史代码补回。</li>
            </ul>
            <Code>{`# 在 python_repl 中执行的 Host SDK 示例
text = fs.read("README.md", start_line=1, end_line=30)
print(text)
files = search.glob("**/*.zig")
result = sh.run("git status --short", timeout=120)
print(result)

# async 委派返回结果或可等待的 handle
child = await rlm.spawn(task="阅读 README 并总结", background=True)
result = await rlm.wait(child)
print(result)`}</Code>
            <p>Shell、媒体、子 Agent 和 Factory SDK 的具体使用分别见<a href="#tech/workflows/workspace">工作区操作</a>与<a href="#tech/workflows/factory">任务拆分工作流</a>。</p>
          </Section>

          <Section id="permission" eyebrow="10 · policy / sandbox / reviewer" title="权限与沙箱">
            <p>权限门决定 Host SDK 的动作是否执行，OS 沙箱约束 Python 与受沙箱包装的 shell。沙箱允许读取宿主文件，主要限制写入位置与网络。工作区写沙箱内的 Python 原生写入可直接发生，ask 对 SDK 编辑的审批不能覆盖所有 Python 原生 I/O。</p>
            <div className="table-scroll"><table className="data">
              <thead><tr><th>模式</th><th>可用沙箱 profile</th><th>Host 动作与回退</th></tr></thead>
              <tbody>
                <tr><td><code>plan</code></td><td><code>read_only</code></td><td>拒绝 SDK 写入、沙箱外 shell 和非只读 MCP。无沙箱时 cell 需要用户审批。</td></tr>
                <tr><td><code>ask</code></td><td><code>workspace_write</code></td><td>SDK 写入询问用户，沙箱内 cell / shell 可执行。沙箱外 shell 或无沙箱 cell 需要审批。</td></tr>
                <tr><td><code>auto_edit</code></td><td><code>workspace_write</code></td><td>放行普通工作区 SDK 编辑，工作区外或受保护 .git 写入仍询问。无沙箱 cell 需要审批。</td></tr>
                <tr><td><code>auto</code></td><td><code>workspace_write</code></td><td>沙箱内 cell / shell 可执行。越过沙箱的编辑、命令和非只读 MCP 进入审查模型。无沙箱时审查整个 cell。</td></tr>
                <tr><td><code>full_access</code></td><td><code>none</code></td><td>Policy 放行动作，不使用 OS 沙箱。</td></tr>
              </tbody>
            </table></div>
            <ul className="bullets">
              <li>Linux 使用 bubblewrap 的只读根挂载与 <code>--unshare-net</code>，按 profile 放行 /tmp、工作区和快照目录，工作区 .git 保持只读。macOS 用 Seatbelt 表达相应写入和网络限制。</li>
              <li>可写工作区取自 Session 的真实工作区。Host 路径按词法规范化，再解析最深已存在祖先的符号链接，判断 inside 和 protected_git。模型传入的 cwd 不会增加可写根。</li>
              <li>启动探测失败或 <code>PYLON_SANDBOX=off</code> 时，实际 profile 为 none。上述人工审批可以由该会话中的“始终允许 cell”授权放行，auto 仍使用审查路径。模式切换需要不同 profile 时，内核在后续执行前保存快照、重启并恢复变量。</li>
              <li>auto 审查模型只接收选取的根用户消息和待执行动作，无工具权限。连续 3 次拦截后的动作、审查失败或动作超限转人工，允许动作会重置拦截计数。</li>
              <li>MCP 的只读标记由服务器声明。非只读调用在 plan 中拒绝，其他模式会结合 <code>always_allow</code>、已授权工具和 auto 审查判断。MCP 副作用无法由本地快照撤销。</li>
            </ul>
            <Sources paths={["zig/engine/policy/policy.zig", "zig/engine/policy/sandbox/sandbox.zig", "zig/engine/agent/reviewer.zig", "zig/engine/session/approval_gate.zig", "zig/engine/kernel/bridge.zig"]} />
          </Section>

          <Section id="persistence" eyebrow="11 · session / state.py" title="持久化">
            <p>会话 JSONL 保存历史与事件，内核快照和 Shadow git 保存恢复所需的状态。加载历史会重建模型上下文与客户端时间线，恢复过程不重新执行历史工具调用。</p>
            <Code>{`$PYLON_HOME/                         默认 ~/.pylon
├── pylond.sock · pylond.sock.pid
├── config.json                      模型默认值、MCP、部分运行设置
├── providers.json                   provider profile 定义
├── provider-auth.json               登录状态与凭据
├── resources.json                   用户 / 内置资源启停
├── memory.md                        用户级 Memory
├── sessions/
│   ├── <id>.jsonl                   树形会话文件
│   └── index.json                   根会话索引
├── session-artifacts/<id>/
│   ├── kernel-state.dill · .json    最新内核快照与清单
│   ├── kernel/<entry>.dill · .json  检查点快照
│   ├── long-tasks.json              目标、调度和验收状态
│   ├── refinements/<id>.json        提案修订记录
│   ├── pending.json                未完成的恢复操作
│   ├── rlm/<child>.jsonl            子会话文件
│   └── bg-N.log                     后台 shell 输出
└── shadow/<workspace hash>.git      独立工作区快照仓库`}</Code>
            <p>这是默认持久会话布局，目录会按需生成。<code>--session-dir</code> 可以改变会话存放位置，<code>--no-session</code> 使用临时状态。配置与会话文件按 owner-only 权限写入。</p>
            <h3>树形会话文件</h3>
            <p>首行为 header，后续 entry 用 <code>id</code> / <code>parent_id</code> 连成树，当前 leaf 确定活跃路径。撤销与分支切换追加指向目标路径的记录，旧分支仍可被查询。</p>
            <div className="table-scroll"><table className="data">
              <thead><tr><th>entry 类型</th><th>保存内容与读取方式</th></tr></thead>
              <tbody>
                <tr><td><code>item</code></td><td>模型历史，包含适配器保存的原生内容。ContextWindow 按当前路径重建请求。</td></tr>
                <tr><td><code>event</code></td><td>客户端事件，attach 时按回放规则投影成界面。</td></tr>
                <tr><td><code>turn</code></td><td>回合起点、文件 commit 和内核快照是否存在。</td></tr>
                <tr><td><code>compaction</code></td><td>压缩后的上下文，早期原文仍可用历史检索读取。</td></tr>
                <tr><td><code>undo / redo</code></td><td>目标、来源 leaf、文件状态和恢复说明。</td></tr>
                <tr><td><code>session_info / usage / semantic</code></td><td>会话元数据、用量、请求来源与执行关联。</td></tr>
              </tbody>
            </table></div>
            <p><code>Journal.appendLine</code> 追加并 flush 缓冲写入，没有每条 fsync 的持久性保证。加载时修复不完整尾行，不能据此保证异常断电时最多只丢一行。EventLog 记录落盘降级状态。</p>
            <h3>内核快照</h3>
            <ul className="bullets">
              <li>使用 magic 头与逐变量 dill 记录。下划线开头的名字、SDK 对象和无法保存的变量不进入可恢复集合，清单记录 skipped。</li>
              <li>payload 与清单分别写临时文件后替换。回合结束时按内核状态拍快照，开始下一轮时把最新快照硬链接为 turn 检查点。</li>
              <li>文件句柄恢复为占位对象，避免重新以写模式打开文件。同一快照连续恢复失败 2 次后停止尝试并报告。</li>
            </ul>
            <h3>Shadow git</h3>
            <p>每个工作区使用独立 bare 仓库，每个会话使用独立 index，隔离用户 Git 配置、HEAD 与 hooks。通过 plumbing 命令建立快照及 turn 变更记录，后者保存写入归属，供默认撤销选择可恢复内容。</p>
            <Code>{`GIT_DIR=<shadow>.git
GIT_WORK_TREE=<workspace>
GIT_INDEX_FILE=<shadow>.git/index-<session>
GIT_CONFIG_NOSYSTEM=1
GIT_CONFIG_GLOBAL=/dev/null
GIT_TERMINAL_PROMPT=0

# 实现使用的核心操作
git add -A
git write-tree
git commit-tree <tree> -m "pylon snapshot"
git update-ref refs/pylon/<session>/<entry> <commit>`}</Code>
            <Sources paths={["zig/engine/session/store.zig", "zig/engine/session/journal.zig", "zig/engine/session/event_log.zig", "zig/engine/session/rewind.zig", "zig/engine/session/shadow_git.zig", "python/ptc_worker/state.py"]} />
          </Section>

          <Section id="undo" eyebrow="12 · session/rewind.zig" title="撤销与重做">
            <p>撤销以根会话的 turn 为单位。运行中的主回合需要先中断，后台任务需要先停止，或在请求中显式设置 <code>kill_bg</code>。默认 <code>restore_files=true</code>、<code>include_unattributed=false</code>，只反向应用有记录的 Agent 写入，保留无法归属的改动。</p>
            <ol className="numbered">
              <li>保存当前文件状态与可用内核快照，为 redo 留下恢复点。</li>
              <li>根据所选 turn 的变更记录计算文件目标，检查是否能恢复。<code>include_unattributed=true</code> 会纳入所选回合快照中的全部改动，<code>restore_files=false</code> 保留磁盘文件。</li>
              <li>原子写 pending.json，再追加挂在目标 turn 父节点下的 undo entry，记录 from_leaf 与恢复元数据。</li>
              <li>执行文件恢复，停止当前内核，把目标快照放到 kernel-state，下次执行惰性 revive。缺少目标快照时内核从空状态开始。</li>
              <li>完成恢复收尾、重建上下文和客户端回放，发出 <code>session.restore_result</code>，分别报告 restored / deleted 路径、文件说明、has_snapshot 与 MCP 副作用。</li>
            </ol>
            <p>Redo 根据 undo 的 <code>from_leaf</code> 恢复。撤销后出现新的提示会形成新分支，使原来的重做路径失效。提交恢复记录后意外退出，加载时可通过 pending.json 继续相应恢复步骤。</p>
            <p>网络请求、MCP 调用以及工作区外写入无法随本地恢复撤销。文件恢复失败会报告，并向模型追加磁盘状态可能不一致的说明。会话分支、历史检索和导入导出见<a href="#tech/workflows/sessions">会话工作流</a>。</p>
            <Sources paths={["zig/core/protocol/commands.zig", "zig/daemon/dispatch_sessions.zig", "zig/engine/session/rewind.zig", "zig/engine/session/shadow_git.zig"]} />
          </Section>

          <Section id="rlm" eyebrow="13 · agent/rlm" title="子 Agent 与后台任务">
            <ul className="bullets">
              <li>子 Agent 是有独立历史和内核的子会话，执行完整模型循环，共享根会话的 Policy 与审批队列。调度器在同一 daemon 内提供 4 个运行名额。</li>
              <li>默认递归深度为 2。<code>/rlm-max-depth N</code> 修改当前会话，<code>--global</code> 同时保存新会话默认值。深度控制可否继续委派，与运行并发数分别生效。</li>
              <li><code>await rlm.gather(tasks)</code> 等待整组结果，<code>await rlm.spawn(..., background=True)</code> 返回 handle，再用 <code>rlm.wait</code> 取结果。<code>spawn_many(max_concurrency=8)</code> 控制并发提交请求，实际执行仍由调度器安排。</li>
              <li>任务可提供 contract、constraints、owned_paths、success_criteria 与 verify。相互覆盖的 owned_paths 会影响兄弟任务调度，SDK 写入检查其范围。结果中的 <code>ok</code> 与 <code>verification.passed</code> 用于判断执行和验收是否成功。</li>
              <li>显式 spawn model、Agent 定义与 <code>subagent_model</code> 参与子任务模型选择，thinking 和 subagent_effort 也可传递。<code>bg.kill</code> 分别中断子会话或终止 shell 进程组。</li>
            </ul>
            <p>Factory 的图定义、参数绑定、运行记录与恢复入口见<a href="#tech/workflows/factory">任务拆分与协作</a>。持续目标、loop、schedule 与 heartbeat 见<a href="#tech/workflows/goals">目标与定时执行</a>。</p>
            <Sources paths={["zig/engine/agent/rlm/scheduler.zig", "zig/engine/agent/rlm/child_options.zig", "python/ptc_worker/sdk/rlm.py", "python/ptc_worker/sdk/agent_family.py"]} />
          </Section>

          <Section id="limits" eyebrow="14 · 预算与常量" title="预算与上限">
            <p>下表使用 KiB / MiB / GiB 表示二进制容量。环境变量、会话参数和固定常量分别标明，表中未提供配置入口的常量需要修改实现才能改变。</p>
            <h3>自动压缩的实际计算</h3>
            <p>从 provider 与模型取得 window 和 output 默认值，再读取三个正整数环境覆盖值。若请求的 output 大于等于 window，改用默认 output 与半个 window 中较小的值。</p>
            <Code>{`usable = max(1, window - output)
default_threshold = usable - floor(usable / 10)
threshold = min(usable, PYLON_AUTO_COMPACT_TOKENS 或 default_threshold)

# 例子，均为 daemon 启动环境
PYLON_CONTEXT_WINDOW=12000
PYLON_MAX_OUTPUT_TOKENS=2000
# 未设置 PYLON_AUTO_COMPACT_TOKENS 时，threshold = 9000
# 设置为 7000 时，threshold = 7000
# 设置为 18000 时，threshold 被限制为 10000`}</Code>
            <p>当估计的请求输入 tokens 达到 threshold 时触发压缩。<code>PYLON_MAX_OUTPUT_TOKENS</code> 在这里参与本地预算预留，实际请求字段还取决于 provider 适配器。例如 Messages 当前请求生成上限固定为 8192。</p>
            <div className="table-scroll"><table className="data">
              <thead><tr><th>名称</th><th>值 / 默认值</th><th>实际作用与来源</th></tr></thead>
              <tbody>{LIMITS.map(([name, value, description, source]) => <tr key={name}><td><code>{name}</code></td><td>{value}</td><td>{description}<div><a href={sourceUrl(source)}><code>{source}</code></a></div></td></tr>)}</tbody>
            </table></div>
            <p>模型窗口默认值是仓库的本地预算策略，可通过上述环境变量适配部署。更多配置示例见<a href="#tech/configuration">配置字典</a>。</p>
          </Section>

          <Section id="tests" eyebrow="15 · 验证" title="验证入口">
            <p>以下是项目开发检查入口，执行端到端测试前需要先重建本地原生二进制。页面中的源码说明与测试入口不代表每次文档更新都执行了这些检查。</p>
            <Code>{`bun run build:zig   # 构建原生 CLI、OpenTUI 与 daemon
bun run test:zig    # Zig 单元测试
bun run test:py     # Python 内核与 SDK 测试
bun test            # 端到端与客户端测试
bun run typecheck  # 开发工具的 TypeScript 检查

# 单独构建文档站
cd site
npm run build`}</Code>
            <p>可按能力阅读对应的测试文件，核对命令、协议和实际断言。provider 测试包含本地模拟服务，不能作为外部账号与真实云端服务的连通性证明。</p>
            <Sources paths={["tests/native-launcher.test.ts", "tests/native-tui.test.ts", "tests/e2e_daemon.test.ts", "tests/supervisor_workers.test.ts", "tests/launch_options.test.ts", "tests/provider_login.test.ts", "tests/mcp_registration.test.ts", "tests/session_actions.test.ts", "tests/turn_harness.test.ts", "python/tests/test_rlm_handles.py", "docs/worker-process-design.md", "package.json", "site/package.json"]} />
          </Section>
        </div>
      </div>
    </div>
  )
}
