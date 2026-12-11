import { useState } from "react"
import { cli, flags, slash, type CommandRow, type State } from "./parity-commands"

const prime = "https://github.com/PrimeIntellect-ai/prime-agent/blob/5efc589ffbd7b0017685b657059c321b304a5500/"
const slashRegistry = prime + "crates/pa-types/src/slash_commands.rs"
const cliRegistry = prime + "crates/pa-cli/src/command_registry.rs"
const codexReview = "https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/src/tasks/review.rs#L53"
const claudeTransport = "https://github.com/anthropics/claude-agent-sdk-python/blob/4a6e2d9bed109c3ecfa589e3df98e3bffc9f12ad/src/claude_agent_sdk/_internal/transport/subprocess_cli.py#L576"

const codexCommands = "https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/slash_command.rs"
const claudeCli = "https://code.claude.com/docs/en/cli-reference"

type Change = "原本已有" | "本次新增" | "本次扩展" | "暂缓"
type Feature = {
  name: string; status: State; change: Change; delta: string; entry: string
  reason: string; scope: string; file: string; reference: string
  related?: [label: string, url: string][]
}
const features: Feature[] = [
  {
    name: "交互、恢复与脚本执行", status: "已支持", change: "本次扩展",
    related: [["Claude Code 的 --print 与 --resume", claudeCli], ["Codex 的 /resume", codexCommands]],
    delta: "原有 TUI 附加与分离，本次增加脚本、CLI 列表和恢复。",
    entry: "session list · resume ID · exec --session ID --jsonl · /detach",
    reason: "CI 只需要一次回答和退出码，开发者随后可能想在终端复查同一段历史。两种入口共享一个 journal，避免为脚本维护第二套会话存储。",
    scope: "终端与脚本复用本机 daemon。exec 可从 stdin 读提示、流式输出事件，并以退出码报告结果。需要人工确认的动作在非交互模式下被拒绝。Claude Agent SDK 的对应实现把参数转换为 Claude CLI 流式输入输出。",
    file: "src/client/headless-cli.ts", reference: claudeTransport,
  },
  {
    name: "会话分叉与历史导航", status: "部分支持", change: "本次新增",
    related: [["Codex 的 /fork", codexCommands], ["Claude Code 的检查点与回退", "https://code.claude.com/docs/en/checkpointing"]],
    delta: "原有 /rewind，本次增加独立分叉和树导航。",
    entry: "/fork [--turn ID] [标题] · /clone · /tree [ID]",
    reason: "调试失败时，需要回到旧回答尝试另一种修法，同时保留手工改过的文件。复制选中路径可以复用原 journal 的回放逻辑。原地切换分支还要协调已连接客户端、内核和未保存的文件修改。",
    scope: "要重答第 12 回合，用 /fork --turn 12。要接着第 12 回合的回答工作，用 /tree 12。撤销后的历史回合也可选。两者都创建新会话，使用新内核和当前工作区文件。Prime 的树还支持在原会话内切换活动分支。",
    file: "zig/engine/session/tree.zig", reference: prime + "crates/pa-daemon/src/session_tree.rs",
  },
  {
    name: "本地迁移、复制与分享", status: "部分支持", change: "本次新增",
    delta: "新增文件迁移、命名、剪贴板和显式分享。",
    entry: "/export [路径] · /import 路径 · /copy [all] · /share gist · session export/import/fork/rename",
    reason: "交接给同事时可发免安装的 HTML。换机器继续工作则需要结构化工具记录。Pylon 和 Prime 的回合 ID、工具事件及内核状态模型不同，跨格式导入需要明确迁移这些字段。",
    scope: "默认导出独立 HTML。Pylon JSONL 保留可续聊的模型记录和工具调用，Markdown 保留可读文本。/copy 取最近完整回答。显式 /share gist 使用本机已登录的 gh 上传 Markdown。持链接者可以阅读。Prime JSONL 仍需要格式转换。",
    file: "zig/engine/session/archive.zig", reference: slashRegistry,
  },
  {
    name: "工作树、旁问与审查", status: "部分支持", change: "本次新增",
    related: [["Claude Code 的 --worktree", claudeCli], ["Codex 的 /diff 与 /review", codexCommands]],
    delta: "新增工作树入口、旁问和变更审查。",
    entry: "--worktree 名称 · /diff · /review [--base BRANCH 或 --commit REV] [重点] · /btw 问题（别名 /side）",
    reason: "两种解法同时改文件时需要独立工作树。主回合运行中，可以在 TUI 输入 /btw 追问细节。主回合等待审批时，daemon 仍可接收客户端发来的 consult.ask，但 TUI 的审批弹窗会隐藏普通输入框。提交前的审查只需读取实际差异，模型无需修改工作区。",
    scope: "工作树隔离文件修改。会话 fork 只复制对话。Pylon 支持审查工作区、分支和指定提交。评审可只读检索对应版本的调用方，并返回带优先级、路径和行号的问题。Codex 的审查任务另建审查对话，处理结构化发现。旁问也禁用工具，答案只返回发起请求的客户端。同一连接、同一主会话内，追问会带上之前成功的旁问问答。/btw cancel 只取消在途旁问，保留已有问答。/btw clear 同时取消在途旁问并清空历史。重连或切换主会话会清空旁问历史。旁问不写入主 journal，与主回合的审批和取消相互独立。",
    file: "zig/clients/tui/workspace.zig", reference: codexReview,
  },
  {
    name: "忙碌时投递与中断", status: "部分支持", change: "本次新增",
    delta: "新增会话内 steer、FIFO 后续回合和 CLI stop。",
    entry: "/steer · /queue · send ID --steer/--follow-up · stop ID",
    reason: "长工具调用期间，用户可能想纠正方向，也可能只想排好下一项任务。分开投递时机可以避免拆散工具请求与结果。持久邮箱还需确认投递、去重以及重启后是否继续执行旧指令。",
    scope: "steer 在模型步骤的边界注入，保留函数调用和返回的配对。不能在本轮接收时进入后续队列。follow-up 按先后开启新回合，stop 清空待处理输入并中断。队列在内存中，缺 Prime 的 --from 发送者身份。",
    file: "zig/engine/agent/steering.zig", reference: prime + "crates/pa-tui/src/session_ui/queue.rs",
  },
  {
    name: "目标预算与完成检查", status: "部分支持", change: "本次新增",
    related: [["Codex 的 /goal", codexCommands]],
    delta: "新增持久目标、预算与可执行完成检查。",
    entry: "/goal --turns 4 --tokens 20000 --seconds 600 --max-gate 3 --gate-timeout 30 修复测试 --gate bun test",
    reason: "长修复任务需要用真实测试判定何时停止。运行者可指定一个项目测试脚本，多个检查也可以由该脚本统一组织。独立多 gate 还需记录各自的结果、重试预算和恢复顺序。",
    scope: "--goal OBJECTIVE [--goal-token-budget N] 可直接启动目标并打开新会话 TUI。模型报告完成后，daemon 在当前工作区按权限模式执行用户指定的命令。非零退出可触发继续，超时和尝试耗尽会记录原因。Pylon 的 gate 超时以秒计，尝试数含第一次。Prime 可重复传多个 gate，也可另限续跑次数。",
    file: "zig/engine/agent/quality_gate.zig", reference: cliRegistry,
  },
  {
    name: "定时任务与心跳", status: "部分支持", change: "本次新增",
    delta: "按会话保存调度，支持 UTC cron、固定间隔，以及由模型决定复查时间的 /loop。",
    entry: "/loop 5m 检查构建 · /schedule cron 0 9 * * 1-5 检查构建 · /schedule pause ID · /schedule resume ID",
    reason: "每天复查构建时，应由 daemon 记住下次执行时间。忙碌会话先完成当前回合。自动插话会改变正在进行的工作，需要额外规定定时消息与手动 steer 的优先级。全局心跳面板还需要跨会话索引。",
    scope: "支持一次性、固定间隔和五段 UTC cron。调度状态按会话持久化。/heartbeat 可建立周期任务。Prime 的全局心跳选择器、忙时 steer 和 follow-up 的投递选择是独立能力。",
    file: "zig/engine/agent/cron.zig", reference: prime + "crates/pa-core/src/cron/store/heartbeat.rs",
  },
  {
    name: "父子任务与递归深度", status: "部分支持", change: "本次扩展",
    delta: "原有子任务和树观察，本次增加家族消息、收集与深度设置。",
    entry: "rlm.agents/send/inbox/collect · /rlm-max-depth [0–8]",
    reason: "父任务需要把失败样例发回给原子任务，或限制一次探索的递归范围。根会话共享深度能约束整棵树。长期全局代理地址簿则要求持久身份和离线消息生命周期。",
    scope: "父子任务可以通信并继续已有会话。根会话的深度上限写入 journal，后代立即读取。家族收件箱和子任务队列属于运行中的 daemon。尚无跨重启邮箱或 --global 深度设置。",
    file: "zig/engine/agent/rlm/scheduler.zig", reference: prime + "skills/agent-message/SKILL.md",
  },
  {
    name: "模型协议、费用与速率", status: "部分支持", change: "本次扩展",
    delta: "默认使用 Responses。启动 daemon 时设置 PYLON_PROVIDER=anthropic 和 ANTHROPIC_API_KEY 即可启用原生 Messages。ANTHROPIC_BASE_URL 默认是 https://api.anthropic.com/v1，ANTHROPIC_MODEL 默认是 claude-sonnet-4-6。已有配置优先，可在 /config 切换。",
    entry: "/provider responses|anthropic · /config · /models · /effort · /tier · /fast · /logout",
    reason: "已有 Anthropic 账号的开发者可以直接使用其原生工具和图片协议。继续扩展到订阅登录或云平台，需要分别维护令牌续期、身份范围和每个协议的流式事件转换。",
    scope: "模型目录只复用同一 provider、同一端点的密钥。Messages 的 /tier auto 使用服务默认，/tier default 请求 standard_only。选择 Anthropic 后，命令面板只显示这两档。/logout 清除当前配置的 key。订阅 OAuth、更多厂商协议及按账户计价仍有缺口。",
    file: "zig/engine/llm/anthropic.zig", reference: prime + "crates/pa-ai/src/providers/anthropic/mod.rs",
  },
  {
    name: "上下文、压缩与本地记录", status: "部分支持", change: "本次扩展",
    related: [["Codex 的 /compact 与 /status", codexCommands]],
    delta: "原有自动与手动压缩，本次增加重点提示、用量、速率和记录位置。",
    entry: "/session · /context · /speed · /system-prompt · /compact [重点] · /logs",
    reason: "排查长对话时，开发者先要知道什么进入了模型、何时压缩、记录存在哪。字节数与服务端 token 是本机可验证的数据。金额还需要按供应商、缓存、账号折扣和时间匹配价格。",
    scope: "可查当前模型、累计 token、历史字节、压缩阈值与最近输出速率。压缩时可指定保留重点。/logs 给出会话 journal 和 artifacts 路径。运行事故时间线、客户端日志检索和云端 trace 上传另需采集链路。",
    file: "src/index.tsx", reference: slashRegistry,
  },
  {
    name: "编辑器 ACP", status: "部分支持", change: "本次新增",
    delta: "新增本地编辑器 stdio ACP v1。",
    entry: "pylon-agent acp · pylon-agent --mode acp",
    reason: "编辑器重启后应能打开昨天的对话，并在原会话继续。复用 daemon 的工作区和权限检查可避免另设权限库。接受外部 MCP 或多个根目录，还需要规定配置来源、信任范围和相对路径归属。",
    scope: "本地 stdio ACP v1 支持新建、列表、载入、提示、取消和关闭。load 回放当前路径的用户、助手与支持的工具事件，随后沿用原会话。编辑器收到文本、思考、Python 工具更新和权限请求。每个会话绑定一个 cwd，MCP 取自 Pylon 配置。外部 mcpServers、多根目录与 A2A 服务仍缺。",
    file: "src/client/acp.ts", reference: prime + "crates/pa-daemon/src/acp/sessions.rs",
  },
  {
    name: "图片与视频", status: "部分支持", change: "本次扩展",
    delta: "原有图片粘贴，本次增加本地文件入口和视频抽帧。",
    entry: "/attach 本地图片 · /attach-video 本地视频",
    reason: "报界面问题时可以直接发截图或短录屏。静帧能复用两个模型协议已有的图片输入。原生视频与音轨需要模型能力发现、上传限制和独立的媒体传输协议。",
    scope: "图片可从路径或剪贴板加入草稿。视频用 ffmpeg 抽取最多 6 张 JPEG。有时长信息时按时长采样。Prime 的 attach-video 会给支持视频的模型传视频内容。音轨和帧之间的动作无法从 Pylon 的静帧还原。",
    file: "src/client/media-attachments.ts", reference: prime + "skills/attach-video/SKILL.md",
  },
  {
    name: "Factory 机器执行", status: "部分支持", change: "本次新增",
    delta: "新增两个本地 CLI 入口。validate 离线校验机器定义和传入的参数。run 在本机 daemon 新建根会话，由父 Python 单元在前台调用 rlm.factory.run。PATH 可指向机器目录或其中的 machine.toml。",
    entry: "pylon-agent factory validate PATH [--params JSON] [--json] · pylon-agent factory run PATH [--params JSON] [--json]",
    reason: "代码评审可以用 next 把检查分给多个 agent，再用 join 汇总结果。Prime format-1 的 agent DAG 在本机即可运行，每个节点执行一次。目前未支持项目 Python 节点、route、循环、foreach 或通用重试。执行由父单元调度，后台托管、断点续跑和跨主机执行仍需独立保存调度进度与任务归属。",
    scope: "params 声明参数类型，inputs 绑定前序节点的类型化输出。子任务用 rlm.factory.emit 提交输出时会校验类型。缺少输出时，父单元会提醒同一子任务一次。max_parallel 限制并发数，max_children 限制子任务总数，max_transitions 限制非入口节点的启动次数，budget 限制整次运行时长。达到预算时，报告保留在途任务 ID，可用 rlm.collect 查询。stdin 和 stderr 均为 TTY 时，每项审批可用 y 或 yes 单次放行。任一被重定向时，待审批操作会被拒绝。",
    file: "python/ptc_worker/sdk/factory.py", reference: prime + "crates/pa-factory/README.md",
  },
  {
    name: "工作区规则、模板与本地包", status: "部分支持", change: "本次扩展",
    related: [["Claude Code 的 CLAUDE.md 和目录规则", "https://code.claude.com/docs/en/memory"]],
    delta: "原有技能发现，本次增加目录规则、模板、本地包和个人脚本。",
    entry: "AGENTS.override.md · CLAUDE.md · .pylon/rules · .claude/commands · package install <本地路径> [--local]",
    reason: "共享仓库可以复用已有 Claude 指令，也可以为项目单独安装技能和提示模板。同一个本地包可以在项目里先更新，个人工具继续使用原版本。远程包源仍需解决来源校验和版本锁定，外部主题仍缺加载入口。",
    scope: "个人和项目目录决定指令来源，带路径选择器的规则会列出适用范围。package 的 install、remove、list、update 四个子命令均支持 [--local]。包源限本地文件系统路径。默认管理 PYLON_HOME，加 --local 则管理当前 cwd/.pylon。两处分别保存安装记录，更新和卸载只影响选中的一处。只有个人技能的 run.py 可通过 skills.run 调用。项目技能可被发现，其 run.py 不提供该入口。",
    file: "zig/engine/extensibility/harness/context.zig", reference: "https://code.claude.com/docs/en/memory",
  },
  {
    name: "Refine 提案与文件修订", status: "已支持", change: "本次扩展",
    delta: "原有技能和记忆提案，本次增加模板、子代理、修订记录及回滚。",
    entry: "/refine · /refine history · /refine rollback ID",
    reason: "把重复修复经验写入规则后，若新规则干扰了其他任务，应能只撤销那一次修改。保存批准前后的文件内容并核对当前版本，可以保留之后的手工编辑。",
    scope: "技能、个人记忆、提示模板和 fork 子代理可以生成待批准的变更。历史按会话列出修订。回滚核对文件仍与批准后的内容相同，再恢复旧内容或移除当时新建的文件。/rewind 另用于回合恢复。",
    file: "zig/engine/extensibility/harness/revisions.zig", reference: prime + "skills/refine/SKILL.md",
  },
  {
    name: "MCP、技能和服务目录", status: "部分支持", change: "本次扩展",
    delta: "原有 MCP 调用与信任面板，本次增加 CLI 配置管理。",
    entry: "mcp add/list/get/remove · /mcp · /skills · /skill:<name>",
    reason: "连接自有工具时，stdio 或一个已知 HTTP 地址就能完成配置。托管目录、服务发现与 OAuth 刷新都涉及第三方身份和服务可用性，单机 daemon 可先复用用户已有凭证。",
    scope: "支持 stdio 与 HTTP、用户服务器配置、项目服务器信任、工具发现和调用。OAuth 账户授权、可搜索插件目录、托管 websearch 和 Prime 云服务尚无对应入口。",
    file: "src/client/manage-mcp.ts", reference: cliRegistry,
  },
  {
    name: "持久内核、编辑与任务观察", status: "已支持", change: "原本已有",
    delta: "本轮之前已有持久 Python、文件工具、权限检查和后台子任务。",
    entry: "python_repl · fs · edit · search · sh · /vars · /tasks",
    reason: "检查大日志时只需把少量结果送回模型，其余对象可留在内核。工具调用统一进入本机 daemon，也便于在工作区修改前向同一用户请求确认。",
    scope: "对象可留在 Python 内核中供后续回合检查。工作区写入、shell 与 MCP 有权限处理。子任务结果和可访问的对话能通过 Python SDK 读取。",
    file: "zig/engine/kernel/tools.zig", reference: prime + "skills/agent-observe/SKILL.md",
  },
  {
    name: "终端输入和个性化", status: "部分支持", change: "本次扩展",
    delta: "原有终端和补全框，本次增加输入历史、实际文件补全、快捷键帮助与 OSC 7501 状态上报。",
    entry: "Ctrl+P/N · @文件 · /hotkeys · /reload · PYLON_TERMINAL_STATUS=1",
    reason: "调试同一条提示时，历史和真实路径能直接减少重复输入。完整主题和键位热重载涉及配置格式、按键冲突和跨终端验证，单用户仍能使用内置键位工作。",
    scope: "可取回输入历史、补全工作区路径并查看快捷键。/reload 刷新技能、MCP 状态与配置，主题和键位文件尚不能热重载。启用 PYLON_TERMINAL_STATUS=1 后，OpenTUI 按 TTY 确认的能力发布状态，非 TTY 时不发布。macOS PTY 配合本机模拟模型实测，成功回合依次发布 idle → working → done，HTTP 400 时由 working 转为 error。关闭开关或终端未应答时，TUI 仍显示回答，状态发布数为零。该次实测中 Ctrl+C 保留末态，/detach 在成功后发布了 idle。当前代码只在连接进入 reconnecting 时复位状态，/detach 主动关闭连接不再触发该复位。",
    file: "src/client/terminal-status.ts", reference: prime + "crates/pa-tui/src/enhanced_keys.rs",
  },
  {
    name: "诊断与发布渠道", status: "部分支持", change: "本次扩展",
    delta: "原有 update 从 npm 安装新版并重启 daemon，doctor 检查本机运行环境，daemon restart 单独重启服务。本次新增只读的 update --check、daemon status 和 daemon logs。/changelog 可离线查看构建时最近 20 条提交，构建缺少 Git 历史时会提示。",
    entry: "doctor · daemon status [--json] · daemon logs [--lines N] · update --check · /changelog",
    reason: "排查连接失败时，先确认原有进程是否还在，拉起新进程会改变故障现场。按时间窗重建 incident 还需要可关联的事件记录。发布更新目前使用 npm latest，nightly、版本回退和离线安装还需要额外的发布渠道或可用的旧版与离线安装包。",
    scope: "daemon status 只向现有 socket 发送 config.get，并用 ps 核对 PID 文件指向的进程，不会拉起 daemon。daemon logs 默认读已有日志的最后 100 行，优先使用 PYLON_DAEMON_LOG 指定的路径，否则读 $PYLON_HOME/pylond.log。只有热重载默认写日志。update --check 只执行 npm view 查询 latest 并与当前版本比较。未知或多余的 update 参数会报错。",
    file: "src/client/cli.ts", reference: cliRegistry,
  },
  {
    name: "远程服务和云端观测", status: "未提供", change: "暂缓",
    delta: "远程 A2A、云追踪和遥测均无产品入口。",
    entry: "Prime --mode a2a · /traces · /telemetry",
    reason: "在同一台机器上，编辑器可连 stdio，排错可读本地记录。对外提供服务则必须新增客户端认证、隔离、撤销和数据保留，成本和暴露范围均超出本机交互所需。",
    scope: "A2A 需要远程监听、客户端认证与上下文路由。云端追踪和遥测需要独立的数据接收、保留和访问机制。本机 ACP 和本地 journal 已能分别服务编辑器与会话回放。",
    file: "src/client/acp.ts", reference: cliRegistry,
  },
  {
    name: "本机 JSONL RPC", status: "部分支持", change: "本次新增",
    delta: "新增原生 pylond 协议的 stdio 桥。",
    entry: "rpc · --mode rpc · rpc --help",
    reason: "本地自动化需要在脚本里看流式事件、回答权限请求并按会话 ID 重连。转发已有 daemon 帧即可复用审批状态。支持 Prime 客户端还需转换两边的命令名、错误和生命周期。",
    scope: "stdin 每行一个 JSON 命令。stdout 返回 type、session_id、seq、payload。协议消费者显式答复审批。Prime RPC 客户端仍需适配层。",
    file: "src/client/rpc-cli.ts", reference: prime + "crates/pa-daemon/src/rpc/mod.rs",
  },
]

type Skill = [name: string, state: State, mapping: string, file: string]
const skills: Skill[] = [
  ["agent-message", "部分支持", "rlm.send/inbox 支持家族消息与子任务续问。", "python/ptc_worker/sdk/rlm.py"],
  ["agent-observe", "部分支持", "rlm.agents/messages/collect 提供可访问的代理、消息与结果。", "python/ptc_worker/sdk/rlm.py"],
  ["attach-image", "部分支持", "TUI /attach <本地图片> 将图片加入草稿。", "src/client/media-attachments.ts"],
  ["attach-video", "部分支持", "/attach-video 转为图片帧，缺原生视频输入。", "src/client/media-attachments.ts"],
  ["compact", "已支持", "/compact [重点] 与自动压缩共用会话上下文。", "zig/engine/agent/loop.zig"],
  ["edit", "部分支持", "本机 edit SDK、预览及权限检查，API 与 Prime 内核有差异。", "python/ptc_worker/sdk/edit.py"],
  ["factory", "部分支持", "父 Python 单元用 rlm.factory.validate 校验本地 agent DAG，用 await rlm.factory.run 前台执行。子任务可用 rlm.factory.inputs() 读取绑定值，用 rlm.factory.emit() 提交输出。", "python/ptc_worker/sdk/factory.py"],
  ["goal", "部分支持", "目标持久化、暂停、恢复、预算及单个完成检查。", "zig/engine/agent/long_tasks.zig"],
  ["mcp", "已支持", "服务器列表、工具发现及调用接入会话权限。", "python/ptc_worker/sdk/mcp.py"],
  ["prime-intellect", "未提供", "缺 Prime 账户、云资源与对应的 SDK 集成。", "zig/engine/kernel/tools.zig"],
  ["refine", "已支持", "提案、逐项批准、历史与修订回滚。", "zig/engine/extensibility/harness/revisions.zig"],
  ["rlm-heartbeat", "部分支持", "周期调度已有。交付模式和全局管理仍有差异。", "src/client/task-commands.ts"],
  ["rlm-review-evidence", "已支持", "内置 review-evidence Markdown 技能指导记录检查范围和证据。", "zig/engine/extensibility/harness/bundled/review-evidence/SKILL.md"],
  ["skill-creator", "已支持", "内置 skill-creator 提供 Pylon 技能编写说明。", "zig/engine/extensibility/harness/bundled/skill-creator/SKILL.md"],
  ["websearch", "未提供", "没有内置托管搜索。用户可自行配置提供搜索工具的 MCP 服务器。", "zig/engine/mcp/registry.zig"],
]

const registries: Array<[string, readonly CommandRow[], string]> = [
  ["斜杠命令", slash, slashRegistry], ["CLI 命令路径", cli, cliRegistry], ["顶层选项", flags, cliRegistry],
]
const states: State[] = ["已支持", "部分支持", "未提供"]

export function Parity() {
  const [filter, setFilter] = useState("全部")
  const [query, setQuery] = useState("")
  const term = query.trim().toLowerCase()
  const matches = (state: State, fields: string[]) =>
    (filter === "全部" || filter === state) && fields.join(" ").toLowerCase().includes(term)
  const rows = features.filter(f => matches(f.status, [f.name, f.change, f.delta, f.entry, f.reason, f.scope, f.file, ...(f.related ?? []).map(([label]) => label)]))
  const skillRows = skills.filter(([name, state, mapping, file]) => matches(state, [name, mapping, file]))
  const groups = registries.map(([name, entries, source]) => ({
    name, source, rows: entries.filter(([usage, state, mapping, file]) => matches(state, [usage, mapping, file])),
  }))
  const commandCount = groups.reduce((sum, group) => sum + group.rows.length, 0)
  const searching = !!term || filter !== "全部"
  return <article className="parity">
    <header className="intro">
      <a className="back-link" href="#research">← 技术调研分析</a>
      <h1>Prime Agent 与 Pylon 功能对照</h1>
      <p>基线为 2026 年 12 月 5 日核对的 Prime Agent 5efc589。索引覆盖 {slash.length} 个内置斜杠命令、{cli.length} 条 CLI 注册路径（含父命令）、{flags.length} 项顶层选项和 {skills.length} 个内置技能。别名和子命令专用参数列在对应条目中。交付阶段以本轮开始前的 Pylon 提交 893d388 为参照。</p>
      <p className="links"><a href={slashRegistry}>Prime 斜杠命令表</a><a href={cliRegistry}>Prime CLI 注册表</a><a href={codexReview}>Codex 审查任务源码</a><a href={claudeTransport}>Claude Agent SDK 调用 CLI 的源码</a></p>
    </header>
    <section className="section">
      <div className="parity-tools">
        <label>搜索能力、命令或参数 <input type="search" value={query} placeholder="/tree、--follow-up、factory…" onChange={e => setQuery(e.target.value)} /></label>
        <label>实现状态 <select value={filter} onChange={e => setFilter(e.target.value)}>
          {["全部", ...states].map(s => <option key={s}>{s}</option>)}
        </select></label>
        <span aria-live="polite">{rows.length} 项能力 · {commandCount} 个命令或选项 · {skillRows.length} 个技能</span>
      </div>
      {rows.length > 0 && <><h2>能力与实现边界</h2>
        <dl className="parity-list">{rows.map(f =>
          <div key={f.name}><dt>{f.name}<small>覆盖程度 · {f.status}</small><small>交付阶段 · {f.change}</small></dt>
            <dd><code>{f.entry}</code><p>{f.delta}</p><p>{f.reason}</p><p>{f.scope}</p>
              <p><code>{f.file}</code> · <a href={f.reference}>上游依据 ↗</a>{f.related?.map(([label, url]) => <span key={label}> · <a href={url}>{label} ↗</a></span>)}</p></dd></div>)}</dl></>}
      {commandCount > 0 && <><h2>上游命令索引</h2>
        <p>左栏保留 Prime 的拼写，右栏给出 Pylon 入口和当前差异。CLI 示例省略可执行文件名 pylon-agent。源码路径以 Pylon 仓库根目录为起点。</p>
        {groups.filter(group => group.rows.length).map(group => <details key={group.name + searching} open={searching || undefined}>
          <summary>{group.name}（{group.rows.length}）</summary>
          <dl className="parity-list">{group.rows.map(([usage, state, mapping, file, line]) => <div key={line}>
            <dt><code>{usage}</code><small>{state}</small></dt>
            <dd><p>{mapping}</p><code>{file}</code> · <a href={group.source + "#L" + line}>Prime 注册项 ↗</a></dd></div>)}</dl>
        </details>)}</>}
      {skillRows.length > 0 && <details key={"skills" + searching} open={searching || undefined}>
        <summary>上游内置技能（{skillRows.length}）</summary>
        <dl className="parity-list">{skillRows.map(([name, state, mapping, file]) => <div key={name}>
          <dt>{name}<small>{state}</small></dt><dd><p>{mapping}</p><code>{file}</code> · <a href={prime + "skills/" + name + "/SKILL.md"}>Prime 技能定义 ↗</a></dd></div>)}</dl>
      </details>}
      {!rows.length && !commandCount && !skillRows.length && <p>没有匹配项。请换一个关键词或实现状态。</p>}
    </section>
  </article>
}
