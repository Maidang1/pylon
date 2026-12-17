import { useState } from "react"
import { cli, flags, primeCurrent, slash, type CommandRow, type State } from "./parity-commands"
import { workers } from "./parity-worker"
import { featureGuides, commandGuide } from "../configuration/guides"
import { sourceUrl } from "../configuration/types"

const prime = primeCurrent
const workerRegistry = primeCurrent + "crates/pa-daemon/src/worker/commands.rs"
const primeRlm = primeCurrent + "prime-agent-runtime/src/rlm/__init__.py"
const slashRegistry = primeCurrent + "crates/pa-types/src/slash_commands.rs"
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
    name: "新会话与首条提示", status: "已支持", change: "本次扩展",
    delta: "创建会话时可以一起指定标题和首条提示。支持带空格的标题、仅命名和仅发送提示。",
    entry: "/new --name \"解析器审查\" -- 检查空输入 · /new 复查结果 · /clear",
    reason: "从一个任务切到另一个任务时，首条消息必须发到新会话。先确认连接和标题，可以防止旧会话收到消息或标题被首条提示覆盖。",
    scope: "新会话确认后才发送正文。首条提示按文本处理，即使以感叹号开头也不会执行命令。/clear 和 /reset 保留原会话并新开空会话。",
    file: "zig/clients/tui/state/new_session.zig", reference: primeCurrent + "crates/pa-tui/src/session_ui/commands.rs#L125-L166",
  },
  {
    name: "空回复恢复与输出截断", status: "部分支持", change: "本次扩展",
    delta: "模型正常停止但只返回空白或推理时，单轮最多重试 3 次。若上下文达到窗口一半或 20 万 token，重试前最多自动压缩一次。",
    entry: "TUI 重试提示 · exec --jsonl · ACP max_tokens",
    reason: "工具完成后还需要模型回答。重试保留已完成的工具结果，避免再次改文件。响应触及输出上限时，残缺的工具调用不能执行。",
    scope: "每次模型请求计入用量。允许静默结束的通知不会触发空回复重试。触及输出上限时，TUI 提示截断，exec 以 1 退出并保留原输出文件，ACP 返回 max_tokens。",
    file: "zig/engine/agent/loop.zig", reference: primeCurrent + "crates/pa-core/src/session_engine/provider_retry.rs#L155-L193",
  },
  {
    name: "交互、恢复与脚本执行", status: "已支持", change: "本次扩展",
    related: [["Claude Code 的 --print 与 --resume", claudeCli], ["Codex 的 /resume", codexCommands]],
    delta: "CLI、TUI、脚本可以打开同一份记录。附加已有会话和创建临时会话都有独立入口。",
    entry: "agents · /sessions · /sessions archived · session list · resume ID · exec --session ID --jsonl · --no-session · /detach",
    reason: "CI 只需要一次回答和退出码，开发者随后可能想在终端复查同一段历史。两种入口共享一个 journal，避免为脚本维护第二套会话存储。",
    scope: "/sessions 里按 Ctrl+G 搜索消息正文，Alt+→ 展开子任务，Ctrl+W 只读旁观，选中结果后按空格回复，Ctrl+O 查看发起子任务的代码。Ctrl+X 需要确认后才会归档。exec 可从 stdin 读提示、流式输出事件，并以退出码报告结果。",
    file: "zig/clients/cli/streaming.zig", reference: claudeTransport,
  },
  {
    name: "会话分叉与历史导航", status: "部分支持", change: "本次新增",
    related: [["Codex 的 /fork", codexCommands], ["Claude Code 的检查点与回退", "https://code.claude.com/docs/en/checkpointing"]],
    delta: "可以在本会话切换分支或把选中的历史复制到新会话。",
    entry: "/tree · /tree --switch 12 · /tree --edit 12 · /fork --turn 12 · /clone",
    reason: "试另一条思路时，保留原来的回答方便比较。原地切换可以继续使用当前 Python 变量。独立分叉适合从空内核复查。",
    scope: "在树中按 Enter 切到选中回答之后，按 e 回到该回合之前并将问题放入编辑框。按 c 或执行 /tree 12 复制至第 12 回合。/fork --turn 12 从该回合前分叉。Shift+L 编辑标签，Ctrl+L 只看带标签的条目，Alt+←/→ 折叠或展开分支。按 s 或加 --summarize 可生成离开分支的摘要。标签保存在当前会话中。Esc 或 /tree --abort 取消。切换保留当前工作区文件。",
    file: "zig/engine/session/tree.zig", reference: prime + "crates/pa-daemon/src/session_tree.rs",
  },
  {
    name: "本地迁移、复制与分享", status: "部分支持", change: "本次新增",
    delta: "新增会话迁移和命名。Prime 的 JSONL、Pylon 的日志与归档、Markdown 都可用作起点。",
    entry: "/resume 路径 · /import 路径 · /import --list-branches 路径 · /import --branch ID 路径 · /import --all-branches 路径 · /export [路径] · /copy [all] · /share gist · --resume · --fork",
    reason: "交接给同事时可发免安装的 HTML。换机器继续工作则需要结构化工具记录。Pylon 和 Prime 的回合 ID、工具事件及内核状态模型不同，跨格式导入需要明确迁移这些字段。",
    scope: "Prime JSONL v1–v3 默认导入活动路径。v2/v3 可预览分支和标签，按 Enter 导入所选路径。用 --all-branches 或 RPC 的 allBranches 可保留整棵可映射的分支树，在 /tree 中切换。原文件和内核状态留在源端。再次恢复同一文件会接着本机副本工作。Pylon 默认导出 HTML，也能导出 Markdown 和自身 JSONL。/share gist 通过本机 gh 显式上传，持链接者可阅读。",
    file: "zig/engine/session/archive.zig", reference: slashRegistry,
  },
  {
    name: "工作树、旁问与审查", status: "部分支持", change: "本次新增",
    related: [["Claude Code 的 --worktree", claudeCli], ["Codex 的 /diff 与 /review", codexCommands]],
    delta: "新增工作树入口、旁问和变更审查。",
    entry: "--worktree 名称 · /diff · /review [--base BRANCH 或 --commit REV] [重点] · /btw 问题（别名 /side）",
    reason: "两种解法同时改文件时需要独立工作树。长任务运行时可以追问细节。提交前的审查只需读取实际差异。",
    scope: "工作树隔离文件，fork 复制对话。审查可选择工作区、分支或指定提交。在主任务或审批期间用 Ctrl+B 进入旁问，Enter 或 Alt+Enter 发到独立面板。回答以 Markdown 流式显示，Ctrl+C 可取消，Ctrl+O 展开输出。面板的 ! 在工作区执行 Bash，!! 还会从旁问上下文排除输出。两种方式都有实际执行效果。",
    file: "zig/clients/tui/workspace.zig", reference: codexReview,
  },
  {
    name: "忙碌时投递与中断", status: "部分支持", change: "本次新增",
    delta: "图文消息排队后可以改文字、换图、撤回或调整顺序。",
    entry: "/steer · /queue · /queue --resume · /queue --clear · /queue --abort · Alt+Enter · Alt+↑ · send [--from AGENT] ID --steer/--follow-up · stop ID",
    reason: "用户的纠正需要尽快生效。普通后续任务可以等当前工作完成，避免拆散工具请求与结果。",
    scope: "忙碌时 Enter 补充当前任务，Alt+Enter 排入后续回合。Alt+↑ 取回消息，Ctrl+Alt+↑ 调整顺序，Esc 恢复草稿。改文字保留原图，添加新图会替换原图。重启后用 /queue --resume 继续。--clear 撤回待发项，--abort 还会中断当前任务。两者都保留收件箱通知。",
    file: "zig/engine/agent/steering.zig", reference: prime + "crates/pa-tui/src/session_ui/queue.rs",
  },
  {
    name: "目标预算与完成检查", status: "部分支持", change: "本次新增",
    related: [["Codex 的 /goal", codexCommands]],
    delta: "持久目标可以跨重启继续。单次自主任务有独立的续轮、回合、token、时间和多项检查预算。",
    entry: "/goal --tokens 20000 修复测试 --gate bun test · /autonomous on --max-continuations 3 --gate \"bun test\" · exec --autonomous",
    reason: "修复任务需要用测试结果判断何时停止。将可复用的长期目标与单次检查分开，能避免下一个问题继续消耗上个任务的预算。",
    scope: "goal.create/get/complete 与用户的目标共用记录，完成请求保留用户检查。--autonomous-gate 可重复，检查按顺序执行，失败后可继续修复。--autonomous-gate-timeout-ms 以毫秒限制单项检查。",
    file: "zig/engine/agent/autonomous.zig", reference: cliRegistry,
  },
  {
    name: "定时任务与心跳", status: "部分支持", change: "本次扩展",
    delta: "TUI、CLI 和模型能查询和调整各自的心跳。/cron 和 CLI 支持一次性任务、间隔和五字段 UTC cron。",
    entry: "/heartbeat --steer 10m 检查构建 · /heartbeat --follow-up 10m 汇总 · /heartbeats · /cron @daily -- 汇总 · rlm_heartbeat.create · schedule add",
    reason: "构建失败可能让正在进行的工作失去意义。steer 在模型完成当前步骤并收到工具结果后投递，优先处理用户输入。常规汇总可用 follow-up 延后处理。",
    scope: "默认间隔 5 分钟。/heartbeats 跨工作区展示用户和模型创建的任务，Enter 查看详情，p 暂停或恢复，s 后按 y 停止。模型只能修改自己创建的心跳。正在处理一个到期心跳时，后续心跳留待下一轮。",
    file: "zig/engine/agent/long_tasks.zig", reference: primeCurrent + "crates/pa-daemon/src/scheduled_jobs.rs#L113-L252",
  },
  {
    name: "委派偏好与递归深度", status: "部分支持", change: "本次扩展",
    delta: "新增 --subagent-effort off|low|medium|high，控制模型主动拆分任务的倾向。",
    entry: "pylon-agent --subagent-effort high · pylon-agent exec --subagent-effort low · /rlm-max-depth 3 --global",
    reason: "独立评审可以并行，简单查找通常本地即可完成。每代子任务的偏好降低一级，避免反复拆分。/effort 仍控制模型推理强度。",
    scope: "偏好在创建会话时指定，恢复后沿用。off 仍允许明确要求的委派。/rlm-max-depth 0 禁止派发。默认深度为 2，可设为 0 至 4,294,967,295，超出范围会报错。子会话继承创建时的上限。--global 同时写入新会话默认值。",
    file: "zig/engine/extensibility/harness/subagent_effort.zig", reference: primeCurrent + "crates/pa-types/src/ai/subagent_effort.rs#L10-L46",
  },
  {
    name: "批量启动与按完成顺序处理", status: "部分支持", change: "本次扩展",
    delta: "具名批量启动，可以指定模型与推理级别。任一子任务结束后就能先检查结果。",
    entry: "rlm.spawn_many(specs, max_concurrency=8) · rlm.collect(handles, timeout_ms=5000, wait_any=True)",
    reason: "快任务可以先暴露失败，父任务能在其他工作进行时跟进。等待后代的父任务会让出执行名额，避免四个父任务同时等待时无人可执行。",
    scope: "max_concurrency 控制提交并发，daemon 有四个执行名额。collect 按传入顺序返回选中项。用 settled 过滤待办，用 ok 判断结果。/context 汇总用量及已知单价的估算费用。",
    file: "zig/engine/agent/rlm/scheduler.zig", reference: primeRlm + "#L377-L459",
    related: [["Prime 的 collect", primeRlm + "#L686-L727"], ["任一任务完成时唤醒", primeCurrent + "crates/pa-daemon/src/rlm_children/host.rs#L757-L883"]],
  },
  {
    name: "会话协作板", status: "部分支持", change: "本次新增",
    delta: "整棵会话树共享帖子、限时认领和投票。TUI 与 CLI 可直接查看，无需调用模型。",
    entry: "/board [主题] · pylon-agent session board latest [主题] --json · rlm.board.post/read/claim/release/vote/tally · @name",
    reason: "多名评审者可以认领文件、共享进度并保留各自结论。认领用于协调分工，SDK 写入范围仍由 owned_paths 控制，投票不能代替审批。",
    scope: "帖子正文中的 @name 可唤醒已完成的子任务或同级任务，忙碌时排队。回执逐个列出结果。重启后保留帖子，不补发通知。面板展示最近 20 条匹配帖子、有效认领和提案摘要，各根会话独立。",
    file: "zig/engine/agent/rlm/board.zig", reference: primeCurrent + "crates/pa-core/src/session_engine/swarm_board.rs#L731-L1088",
    related: [["Prime 的 Python 接口", primeCurrent + "prime-agent-runtime/src/rlm/board.py#L36-L163"]],
  },
  {
    name: "家族消息与未读收件箱", status: "部分支持", change: "本次扩展",
    delta: "根会话可以发现同一工作区的其他根会话，向休眠会话投递消息，或让子任务按角色查找家族成员。",
    entry: "rlm.agents(include_external=True) · rlm.send · rlm.inbox.count · rlm.inbox.read · agent_messages_status · agent_messages_pause · agent_messages_resume · agent_messages_clear · agent_message.send · agent_observe.list_agents",
    reason: "先处理一位评审者的反馈时，其他人的未读消息应当保留。按发送者名称和到达时间筛选可以避免一次读空整个收件箱。",
    scope: "外部会话使用 session:ID 寻址。子任务只能看到自己的家族。未读内容可以按发送者、消息类型和时间读取。rpc --prime --daemon 可以暂停接收、恢复和清理未读来信。重启后解除暂停，清理来信会保留心跳和 Bash 通知。",
    file: "zig/engine/agent/rlm/inbox.zig", reference: primeRlm + "#L801-L875",
  },
  {
    name: "模型路由与额度恢复", status: "部分支持", change: "本次新增",
    delta: "可单独指定图像模型和辅助模型，也可为同一个模型配置备用提供方。",
    entry: "imageModel · auxiliaryModel · allowedModels · retry.failover · retry.provider.waitForUsage",
    reason: "主模型看不到图片时可以把带图请求交给视觉模型。遇到较长的额度等待时可释放当前连接，避免不断重试或重复执行工具。",
    scope: "备用提供方需要显式配置。收到带明确恢复时间的 429 后，符合条件的根任务可按预算延时继续。切换分支或模型会使旧的恢复请求失效。",
    file: "zig/engine/agent/provider_park.zig", reference: prime + "crates/pa-core/src/session_engine/provider_park.rs",
    related: [["图像路由", prime + "crates/pa-core/src/session_engine/image_model_routing.rs"], ["备用提供方", prime + "crates/pa-core/src/session_engine/provider_failover.rs"]],
  },
  {
    name: "模型协议、费用与速率", status: "部分支持", change: "本次扩展",
    delta: "支持 Responses、Chat Completions、Anthropic Messages、Google Gemini 和 Amazon Bedrock ConverseStream。支持 Azure OpenAI、Vertex AI、Mistral 和显式配置的 Codex Responses。",
    entry: "/login · /login ID device · /login ID oauth · /provider ID · /model ID · /tier · /fast · auth refresh · /logout",
    reason: "同一台机器上的不同工作可能使用不同账号。选择已保存的提供方，或仅为本次请求指定密钥，可以保留原有项目设置。",
    scope: "可用本地密钥、设备授权或 PKCE 登录已配置的提供方。Bedrock 支持 Bearer、SigV4 和模型目录。Codex OAuth 可选 SSE、WebSocket 或复用上次响应。Mistral 请求使用当前会话的 x-affinity，切换到其他路由时移除。/fast 只对识别为支持 priority 的模型开放。云端能力取决于账号和端点，测试使用本地模拟服务。",
    file: "zig/engine/llm/anthropic.zig", reference: prime + "crates/pa-ai/src/providers/anthropic/mod.rs",
  },
  {
    name: "上下文、压缩与本地记录", status: "部分支持", change: "本次扩展",
    related: [["Codex 的 /compact 与 /status", codexCommands]],
    delta: "用量按来源和模型分组。提示词、压缩记录、日志和当前分支的追踪都有检查入口。",
    entry: "/session · /context · /speed [on|off] · /system-prompt · /compact [重点] · /logs · prompt --json",
    reason: "排查长对话时，需要区分最新上下文占用、整段对话的累计用量和多代理的总开销。",
    scope: "/context 列出缓存命中、子任务用量和费用估算，缺价格的调用单列。/speed 展示最近速度和加权平均值。/logs 列出日志大小、会话记录和制品目录，按 r 刷新。",
    file: "zig/clients/tui/state/state_session.zig", reference: primeCurrent + "crates/pa-types/src/slash_commands.rs#L58-L81",
  },
  {
    name: "编辑器 ACP", status: "部分支持", change: "本次新增",
    delta: "新增本地编辑器 stdio ACP v1。",
    entry: "pylon-agent acp · pylon-agent --mode acp",
    reason: "编辑器重启后应能打开昨天的对话，并在原会话继续。复用 daemon 的工作区和权限检查可避免另设权限库。接受外部 MCP 或多个根目录，还需要规定配置来源、信任范围和相对路径归属。",
    scope: "stdio ACP v1 支持新建、列表、载入、提示、取消和关闭。load 回放当前路径，编辑器可接收文本、思考、图片、Python 更新及权限请求。每个会话绑定一个 cwd，使用 Pylon 配置的 MCP。",
    file: "zig/clients/acp/acp.zig", reference: prime + "crates/pa-daemon/src/acp/sessions.rs",
  },
  {
    name: "图片与视频", status: "部分支持", change: "本次扩展",
    delta: "草稿可以连续添加图片、原生短视频或视频采样帧，Python 工具也可将媒体返回给模型。",
    entry: "/attach 本地图片 · /attach --clipboard · /attach-video --native 录屏.mp4 · /attach-video --frames 4 本地视频 · attach_image · attach_video",
    reason: "报界面问题时可以直接发截图或短录屏。需要听到声音时保留短录屏的音轨。较长录屏可只选取几张画面，减少输入大小。",
    scope: "图片可用路径、文件 URL 或剪贴板添加。RPC 重开会话时可恢复有附件的用户和 Python 输出图片，缺失时保留文字并提示。控制器可用 elide_snapshot_images 省略工具图片内容，已识别的图片会返回宽高。Gemini 原生接收带音轨的 MP4 和 WebM，终端单段上限 5 MiB。其他协议通过 ffmpeg 采样，默认最多 6 张。显式指定 --frames 可在任意协议取 1–12 张静帧。",
    file: "zig/clients/tui/client_media.zig", reference: prime + "skills/attach-video/SKILL.md",
  },
  {
    name: "Factory 机器执行", status: "部分支持", change: "本次扩展",
    delta: "支持角色继承、文件输出、常驻子任务、参数绑定、foreach 分发、Python 节点、条件路由、循环、重试、预算和后台断点续跑。",
    entry: "/factory · /factory on · /factory run NAME --params JSON · /factory runs · factory compile · factory start · factory watch · factory resume · factory_activity",
    reason: "审查变更文件时，文件数量要到运行中才知道。显式 max 限制单个节点的工作量，报告列出被截掉的数量，避免把部分审查误认为全部完成。",
    scope: "机器按项目、内置、用户优先级发现。Enter 校验，x 前台运行，b 后台运行，l 打开运行列表。g 查看图，n 检查节点，f 浏览模板和产物，e 检查事件。后台运行可跨终端继续，续跑前核对机器指纹。factory_activity 可用 run 启动已注册的定义，node 检查节点实例，watch 等待变化，stop 和 resume 管理当前会话的任务。overview 仅汇总同工作区活动。",
    file: "python/ptc_worker/sdk/factory.py", reference: primeCurrent + "crates/pa-factory/src/graph.rs#L142-L165",
    related: [["Prime 的逐项执行", primeCurrent + "prime-agent-runtime/src/rlm/factory.py#L4520-L4722"], ["Prime 的机器面板", primeCurrent + "crates/pa-tui/src/factory_view.rs"]],
  },
  {
    name: "工作区规则、模板与本地包", status: "部分支持", change: "本次扩展",
    related: [["Claude Code 的 CLAUDE.md 和目录规则", "https://code.claude.com/docs/en/memory"]],
    delta: "项目和个人可分别安装本地、npm、Git 来源的包，并按资源开关技能、模板与主题。",
    entry: "AGENTS.override.md · CLAUDE.md · .pylon/rules · package install SOURCE [--local] · config · /config resources · /plugins",
    reason: "共享仓库可以复用已有 Claude 指令，也可以为项目单独安装技能和提示模板。项目可以先试用新版包，个人环境继续保留原来版本。",
    scope: "安装记录区分项目和个人。资源开关使用完整 ID，避免同名资源相互覆盖。/plugins 可从已配置的市场搜索、安装、启停和移除插件。--theme FILE.json 可加载外部主题，/reload 重读技能、主题和键位。",
    file: "zig/engine/extensibility/harness/context.zig", reference: "https://code.claude.com/docs/en/memory",
  },
  {
    name: "Refine 提案与文件修订", status: "已支持", change: "本次扩展",
    delta: "提案扩展到提示、模板和子代理。内核提供可编辑的 rlm.harness，以及当前状态、历史和回滚。",
    entry: "/refine · /refine auto on · /refine history · /refine rollback ID · rlm.harness · get_harness_state",
    reason: "把重复修复经验写入规则后，若新规则干扰了其他任务，应能只撤销那一次修改。保存批准前后的文件内容并核对当前版本，可以保留之后的手工编辑。",
    scope: "用户审批的文件修订会核对当前内容再回滚。会话和个人的模型笔记按作用域保存。自动改进默认关闭。开启后，压缩可触发额外的模型请求。full_access 下可自动写入，其他模式需审批。",
    file: "zig/engine/extensibility/harness/revisions.zig", reference: prime + "skills/refine/SKILL.md",
  },
  {
    name: "MCP、技能和服务目录", status: "部分支持", change: "本次扩展",
    delta: "新增 HTTP 登录、连接和插件检索、工具搜索、参数说明及调用。",
    entry: "mcp add · mcp login · /mcp · set_mcp_static_token · remove_mcp_connection · replace_acp_mcp_servers · /plugins · mcp.list_connections · mcp.search_tools · mcp.describe_tool",
    reason: "工具很多时，模型可以先查找候选，再查看需要的参数并调用。知道工具名称不会自动获得项目服务器的信任。",
    scope: "/mcp 按 c 搜目录，l 确认 OAuth 授权，p 输入隐藏的令牌，d 确认移除凭据。临时 ACP 服务按所有者替换。/plugins 可按类别搜索，Ctrl+O 管理连接，Ctrl+A 添加本地、Git 或 npm 来源，Ctrl+G 注册和管理市场，Ctrl+U 更新所选插件或市场。项目服务器和实际调用保留信任与权限检查。独立 websearch 可接入用户配置的检索服务。",
    file: "zig/clients/cli/manage.zig", reference: cliRegistry,
  },
  {
    name: "持久内核、编辑与任务观察", status: "已支持", change: "本次扩展",
    delta: "持久 Python 内核复用变量、文件工具和权限检查。rlm.bash 增加持久 shell 与后台完成通知。",
    entry: "python_repl · fs · edit · sh · rlm.bash · rlm.persistent_shells · /vars · /tasks",
    reason: "检查大日志时只需把少量结果送回模型，其余对象可留在内核。工具调用统一进入本机 daemon，也便于在工作区修改前向同一用户请求确认。",
    scope: "对象可留在 Python 内核中供后续回合检查。工作区写入、shell 与 MCP 有权限处理。子任务结果和可访问的对话能通过 Python SDK 读取。",
    file: "zig/engine/kernel/tools.zig", reference: prime + "skills/agent-observe/SKILL.md",
  },
  {
    name: "终端输入和个性化", status: "部分支持", change: "本次扩展",
    delta: "输入历史、文件补全、草稿暂存、外部编辑与按键帮助共用当前会话。",
    entry: "Ctrl+S · Ctrl+G · Alt+M · Shift+Alt+M · Ctrl+P/N · @文件 · /hotkeys · /reload · OSC 7501",
    reason: "编写长提示时，可以先把当前草稿连同附件收好，处理另一件事后再恢复。外部编辑器便于修改多行文本。",
    scope: "输入框中 Ctrl+S 暂存或恢复，Ctrl+G 打开外部编辑器。Alt+M 切换模型。/hotkeys 展示实际绑定与冲突。/reload 重读主题与键位，配置解析失败时保留可用设置。终端应答 OSC 7501 探测后自动发布 idle、working、done、blocked、error 状态，审批或信任提示和提问分别标记 permission 与 question，相同状态不重复写出。",
    file: "zig/clients/tui/keybindings.zig", reference: prime + "crates/pa-tui/src/enhanced_keys.rs",
  },
  {
    name: "诊断与发布渠道", status: "部分支持", change: "本次扩展",
    delta: "新增后台服务诊断、时间窗事件查询、受控关闭、稳定与 nightly 渠道和版本回退。",
    entry: "status · doctor --fix · incident · shutdown · daemon logs · update --check · /update · /nightly · /changelog",
    reason: "诊断时先查原有进程和日志。切换试用版本前保留安装记录，便于回退。",
    scope: "TUI 确认后后台安装，当前进程继续工作。CLI 支持检查、切换渠道、安装本地 tgz 和回滚。可用版本取决于 npm 仓库。--source 记录来源，不下载文件。",
    file: "zig/clients/cli/update.zig", reference: cliRegistry,
  },
  {
    name: "本地追踪预览", status: "部分支持", change: "本次新增",
    delta: "当前分支可在本机查看步骤和诊断，也可以预览准备上传的 JSON。",
    entry: "/traces status · /traces preview · /traces login · /traces upload-current · /traces upload-all · pylon-agent trace",
    reason: "排查重试、失败或撤销时，先看发生问题的步骤和耗时，能减少翻阅整段对话的时间。",
    scope: "预览中按 p 看步骤，v 看上传数据，r 刷新。上传需配置接收端并授权。upload-all 逐个报告当前工作区未归档根会话的发送结果。",
    file: "zig/clients/tui/state/traces.zig", reference: primeCurrent + "crates/pa-tui/src/session_ui/share.rs#L89-L171",
  },
  {
    name: "远程服务和云端观测", status: "部分支持", change: "本次新增",
    delta: "新增 A2A HTTP 服务。匿名用量和追踪元数据分别配置、分别授权，默认关闭。",
    entry: "--mode a2a · --a2a-clients · --a2a-max-contexts · /traces upload-current · /telemetry",
    reason: "远程调用方需要各自的认证和上下文。先预览采集内容，便于决定哪些数据适合交给自有服务。",
    scope: "A2A 默认使用本机回环地址，支持客户端令牌、公开地址和上下文上限。遥测需自配接收端。本地实现未验证 Prime 托管账号和生产服务的互操作性。",
    file: "zig/clients/a2a/server.zig", reference: cliRegistry,
  },
  {
    name: "内核 Bash 任务", status: "部分支持", change: "本次新增",
    delta: "显示当前 Python 内核中 rlm.bash 进程组的命令、PID、运行时长和状态。执行中的单元也能查。",
    entry: "/shells · /tasks 按 b · list_kernel_bash · tail_kernel_bash · kill_kernel_bash",
    reason: "脚本在等待一个长命令时，用户需要看最近的输出，确认卡住的是哪一项，单独停止它并保留其他任务。",
    scope: "Enter 读最近 50 行，m 读 200 行，PgUp 和 PgDn 滚动，r 刷新。按 k 和 y 确认停止。只管理当前内核登记的进程组，持久任务要先由 SDK 恢复。",
    file: "zig/clients/tui/shell_ui.zig", reference: prime + "crates/pa-tui/src/bash_view.rs",
    related: [["Prime 的内核 Bash 控制", prime + "crates/pa-daemon/src/user_bash.rs"]],
  },
  {
    name: "本机 JSONL RPC", status: "部分支持", change: "本次新增",
    delta: "已接入固定版本的 104 个 worker 请求名。按名称统计包含部分支持项，跨主机调度和控制器重启仍有差异。",
    entry: "rpc · rpc --prime · rpc --prime --daemon · --mode rpc · rpc --help",
    reason: "自动化脚本需要接收流式输出、回答权限请求并按会话恢复。显式选择协议能让现有客户端继续运行。",
    scope: "原生 rpc 可以回答权限请求和提问。--mode rpc 按首条请求选择协议。Prime 模式支持消息流、会话切换、export_jsonl、import_jsonl、get_queue、mutate_queued_message、clear_queue、abort_and_clear_queue 和 abort_compaction。--daemon 还支持 get_model_catalog、start_side_question 和 abort_side_question。脚本可用 prompt_and_wait 等最终结果，用 wait_for_idle 设置超时，或用 wait_for_headless_completion 查看自治检查结果。abort_and_send_queued 会中止当前回合并续发排队消息。交互审批会被拒绝，提问会取消。",
    file: "zig/clients/rpc/prime.zig", reference: prime + "crates/pa-daemon/src/rpc/mod.rs",
    related: [["Prime 的 worker 请求清单", prime + "crates/pa-daemon/src/worker/commands.rs#L37-L167"]],
  },
  {
    name: "会话连接、分页与退出", status: "部分支持", change: "本次新增",
    delta: "创建会话时可选临时存储或单独目录。重连可以观察正在运行的回合，用事件游标判断是否需要新快照。",
    entry: "create · attach · detach · noSession · sessionDir · slim_attach · chunked_snapshot · windowed_snapshot · elide_snapshot_images · get_messages · kill · shutdown",
    reason: "长对话可先显示最近 512 条消息，再向前加载。多个终端同时查看任务时，观察者退出应让主任务继续运行。",
    scope: "挂接记录属于当前控制器。shutdown 保留调度，kill 默认归档当前会话树并取消任务。两者均保留其他会话。分布式 supervisor 交接仍有差异。",
    file: "zig/clients/rpc/lifecycle.zig", reference: prime + "crates/pa-daemon/src/worker/connection.rs#L795-L966",
    related: [["Prime 的关闭与快照", prime + "crates/pa-daemon/src/worker/lifecycle.rs"]],
  },
  {
    name: "模型传输与中止重试", status: "部分支持", change: "本次新增",
    delta: "Codex OAuth 支持 auto、sse、websocket 和 websocket-cached。重试期间可查询当前次数，单独取消退避或重试中的请求。",
    entry: "set_transport · abort_retry · get_connection_state · auto_retry_start · auto_retry_end",
    reason: "网络故障时要判断模型是否已开始输出。只在首次输出前回退到 HTTP，避免重复生成已经显示的回答。",
    scope: "偏好由本机 daemon 共享，缓存连接按会话隔离。上下文匹配时复用 previous_response_id。测试使用本机模拟端点，未使用真实订阅。",
    file: "zig/clients/rpc/transport.zig", reference: prime + "crates/pa-daemon/src/setting_switches.rs",
  },
  {
    name: "自定义消息和请求关联", status: "部分支持", change: "本次新增",
    delta: "控制器可追加自定义记录、为下一回合暂存上下文、标记订阅提示已读。代理消息通过本机收件箱唤醒目标。",
    entry: "append_custom_message · restore_next_turn · mark_anthropic_warning_shown · worker_deliver_message · get_semantic_edges",
    reason: "编辑器重启后需要恢复待发上下文。复盘任务时，还需要知道哪次模型请求触发了压缩、子任务及其返回或取消。",
    scope: "自定义内容按用户级输入处理，隐藏显示仍会写入日志。内部收件箱和子任务状态通知由 daemon 写入。请求关系只返回有记录的边。",
    file: "zig/clients/rpc/custom.zig", reference: prime + "crates/pa-daemon/src/session_custom.rs",
    related: [["Prime 的语义关联查询", prime + "crates/pa-daemon/src/worker/commands.rs#L84"]],
  },
  {
    name: "控制器暂停输入和取消请求", status: "部分支持", change: "本次新增",
    delta: "同一连接上的多个调用方可以分别暂停投递。按 admissionId 撤回未发送的消息，或中断对应的运行回合。",
    entry: "acquire_session_input_pause · release_session_input_pause · cancel_prompt_admission · retire_continuations",
    reason: "用户在编辑排队消息时，其他调用方可能恰好结束任务。每个调用方都释放暂停后再投递，能避免发出编辑中的内容。",
    scope: "暂停只影响当前控制器尚未发出的输入。已经到达 daemon 的消息要按预览编辑。停止续跑会暂停活跃目标，保留目标文本，不改动定时任务。",
    file: "zig/clients/rpc/admission.zig", reference: prime + "crates/pa-daemon/src/session_input_pause.rs",
    related: [["Prime 的请求取消", prime + "crates/pa-daemon/src/prompt_admission.rs"]],
  },
  {
    name: "控制器恢复队列和管理会话", status: "部分支持", change: "本次扩展",
    delta: "可按活动会话或同工作区的日志路径改名。待发送的图文、自定义消息和预览会自动保存，重启后可先检查再投递。",
    entry: "rename · rename_saved_session · delete_saved_session · update_snapshot · restore_actions · resume_queue",
    reason: "控制器重连后要保留已有输入。快照里有无法恢复的消息时，用户仍然能继续编辑原队列。",
    scope: "恢复动作默认追加，replace 可显式替换。自定义消息和直接投递各占一轮。编辑心跳提醒会解除调度关联，保留用户改动。已有原生待处理消息、内部通知或不支持的动作时拒绝恢复。只有未加载的本机根会话可按日志绝对路径删除。",
    file: "zig/clients/rpc/restore_actions.zig", reference: prime + "crates/pa-daemon/src/session_custom.rs",
    related: [["Prime 的会话改名", prime + "crates/pa-daemon/src/saved_session_commands.rs"]],
  },
  {
    name: "控制器查询会话和上下文", status: "部分支持", change: "本次扩展",
    delta: "可读取会话信息、消息、上下文、连接状态及子任务累计用量，按角色过滤后分页。",
    entry: "get_session_context · get_session_header · get_session_messages · get_context_tree · get_connection_state",
    reason: "外部客户端需要看到本次运行的模型和各子任务的实际消耗，才能决定是否继续派发。",
    scope: "按已连接会话读取当前有效历史。窗口大小未知时不推算占用比例。已移除的子任务不再单独显示。",
    file: "zig/clients/rpc/stats_rpc.zig", reference: prime + "crates/pa-daemon/src/state_getters.rs",
  },
  {
    name: "控制器查询资源与搜索历史", status: "部分支持", change: "本次扩展",
    delta: "可以查看系统提示、Python 工具定义、可见资源和启用的 MCP 连接，分页列出保存的会话。",
    entry: "get_resource_snapshot · get_system_prompt · get_tool_definition · get_mcp_connections · list_saved_sessions · search_session_content",
    reason: "调试技能和工具加载时，需要确认模型实际收到了什么，以及哪些连接可以用。",
    scope: "MCP 只列出已信任并启用的连接，省略认证材料。全文搜索使用当前工作区内的用户和助手正文，跨项目只列目录信息。",
    file: "zig/clients/rpc/resources_rpc.zig", reference: prime + "crates/pa-types/src/daemon/command.rs",
  },
  {
    name: "控制器浏览分支和取消摘要", status: "部分支持", change: "本次扩展",
    delta: "可标记历史节点、回到指定用户输入或最终回答、生成分支摘要，也可以从同一个连接取消摘要。",
    entry: "get_session_tree · set_session_entry_label · get_user_messages_for_forking · navigate_tree · abort_branch_summary",
    reason: "长任务切换方向时，控制器可以先保存旧分支的关键结论。取消摘要后用户仍能留在原分支。",
    scope: "使用 Pylon 本地回合和条目 ID。只允许切到可恢复的回合边界。文件和 Python 变量保持当前状态。",
    file: "zig/clients/rpc/tree_rpc.zig", reference: prime + "crates/pa-daemon/src/branch_navigation.rs",
  },
  {
    name: "模型提示词和加载顺序", status: "部分支持", change: "本次新增",
    delta: "通过 model-prompts.toml 按模型追加指令。prompt --json 提供每一层的来源、字符数和缓存前缀字节数。",
    entry: "prompt --model ID --json · --system-prompt · --append-system-prompt · --no-context-files",
    reason: "同一工作区的模型可能需要不同的工具提示。查看实际生效的内容有助于排查重复加载和缓存问题。",
    scope: "规则按顺序合并，重复文件只加载一次。配置有误时整组停用并给出诊断。同一模型在上下文窗口内复用提示词。切换模型时重新匹配对应规则，每次调用前追加当前模型笔记。",
    file: "zig/engine/extensibility/harness/model_prompts.zig", reference: prime + "crates/pa-core/src/prompts/model_prompts.rs",
  },
  {
    name: "模型发起的新会话和进度", status: "部分支持", change: "本次扩展",
    delta: "模型可查找可用模型、创建独立会话、更新进度、改名并在工具结果返回后结束当前回合。",
    entry: "rlm.create_session · rlm.find_models · rlm.progress_note · rlm.rename · rlm.end_turn",
    reason: "需要独立交接的任务应有自己的历史。已有会话里的短任务可以直接通过进度和结果跟踪。",
    scope: "新会话沿用启动配置。进度保存在任务历史中。end_turn 只在当前执行成功后生效，批量调用仍要完整返回工具结果。",
    file: "python/ptc_worker/sdk/session_controls.py", reference: primeRlm,
  },
  {
    name: "从 Python 技能调用宿主", status: "部分支持", change: "本次新增",
    delta: "单独的 Python 技能模块可用 from rlm import host_request, host_request_sync, emit，也可以从 rlm.board 导入当前协作板。",
    entry: "rlm.host_request · rlm.host_request_sync · rlm.emit · host_request(\"rlm.run\", payload) · rlm.collect",
    reason: "把单元格里的代码封装成模块后，仍需要访问同一会话里的子任务、收件箱和显示区。",
    scope: "只在当前内核中提供模块，沿用本次执行的权限和取消信号。rlm.run 支持模型、推理和委派偏好。emit 优先显示图片，文字和 JSON 走单元格输出。宿主请求仅限本地支持的方法。",
    file: "python/ptc_worker/sdk/host_bridge.py", reference: primeRlm + "#L221-L254",
  },
  {
    name: "模型目录的后台刷新", status: "部分支持", change: "本次新增",
    delta: "控制器先获得本地快照，再并行查询已配置的提供方。结果变化时收到通知，可以重新读取。",
    entry: "rpc --prime --daemon · get_model_catalog · model_catalog_changed · reload · waitForRefresh",
    reason: "一个慢接口不应卡住模型选择。按账号隔离查询也能避免把启动密钥发往其他提供方。",
    scope: "同一连接内合并刷新请求。单个接口失败时保留上次成功结果。--offline 禁止发现请求。不同控制器分别维护快照，不跨连接广播。",
    file: "zig/clients/rpc/model_catalog.zig", reference: prime + "crates/pa-daemon/src/model_catalog.rs",
  },
  {
    name: "控制器管理子任务和会话设置", status: "部分支持", change: "本次扩展",
    delta: "可以查看子任务、取消执行、从名册移除已停止的子任务，读取和修改递归深度或调整服务等级。",
    entry: "get_rlm_children · cancel_rlm_child · delete_rlm_subagent · get_rlm_max_depth_status · set_rlm_max_depth · set_service_tier",
    reason: "外部控制器需要区分停止执行和移除记录，避免关闭进度视图时中断仍在运行的任务。",
    scope: "按直接子任务 ID 操作。运行中的任务要先取消再移除。服务等级在当前控制器连接上生效，切换提供方时清除。",
    file: "zig/clients/rpc/daemon.zig", reference: prime + "crates/pa-daemon/src/rlm_surface.rs",
  },
]

type Skill = [name: string, state: State, mapping: string, file: string]
const skills: Skill[] = [
  ["agent-message", "已支持", "agent_message.send 按角色、名称或会话 ID 投递，回执区分已送达和排队。", "zig/engine/extensibility/harness/bundled/agent-message/SKILL.md"],
  ["agent-observe", "已支持", "agent_observe.list_agents、get_agent 读取家族关系、活动和进度。", "zig/engine/extensibility/harness/bundled/agent-observe/SKILL.md"],
  ["artifact", "部分支持", "artifact 支持身份、列表、发布和删除。需配置私有接收端，依然受权限策略约束。", "zig/engine/extensibility/harness/bundled/artifact/SKILL.md"],
  ["attach-image", "已支持", "attach_image 可按路径附加多张图片，TUI 也支持剪贴板。", "zig/engine/extensibility/harness/bundled/attach-image/SKILL.md"],
  ["attach-video", "部分支持", "Gemini 支持通过 attach_video 和 /attach-video 发送含音轨的 MP4、WebM。其他协议使用 ffmpeg 采样静帧。", "zig/engine/extensibility/harness/bundled/attach-video/SKILL.md"],
  ["compact", "已支持", "compact.status、compact.run 与 /compact 共用历史压缩逻辑。", "zig/engine/extensibility/harness/bundled/compact/SKILL.md"],
  ["edit", "已支持", "await edit(path, old_str, new_str) 校验读取时的文件版本、唯一匹配和写入权限。保留 edit.replace 与 edit.create。", "zig/engine/extensibility/harness/bundled/edit/SKILL.md"],
  ["factory", "部分支持", "rlm.factory 可发现机器、校验、运行、观察、停止和续跑，支持 foreach、Python 节点、文件副本、缺失输出补交与多个 join。", "zig/engine/extensibility/harness/bundled/factory/SKILL.md"],
  ["goal", "已支持", "goal.create、goal.get、goal.complete 读写持久目标，保留用户指定的完成检查。", "zig/engine/extensibility/harness/bundled/goal/SKILL.md"],
  ["mcp", "已支持", "可按插件、连接和工具搜索，查看参数后通过宿主调用。", "zig/engine/extensibility/harness/bundled/mcp/SKILL.md"],
  ["prime-intellect", "部分支持", "指导使用用户已安装并授权的 Prime CLI 或 SDK。Pylon 不附带外部账号或计算资源。", "zig/engine/extensibility/harness/bundled/prime-intellect/SKILL.md"],
  ["refine", "已支持", "rlm.harness 管理提示笔记、技能和记忆，/refine 可审批并回滚文件修订。", "zig/engine/extensibility/harness/bundled/refine/SKILL.md"],
  ["rlm-heartbeat", "已支持", "rlm_heartbeat 创建、列出、更新和删除模型发起的心跳，用户可在 /heartbeats 管理。", "zig/engine/extensibility/harness/bundled/rlm-heartbeat/SKILL.md"],
  ["rlm-review-evidence", "已支持", "记录审查范围、重现方式、证据与未验证项，保留 Pylon 的 review-evidence。", "zig/engine/extensibility/harness/bundled/rlm-review-evidence/SKILL.md"],
  ["skill-creator", "已支持", "说明 Pylon 技能的命名、元数据、内容和检查方式。", "zig/engine/extensibility/harness/bundled/skill-creator/SKILL.md"],
  ["websearch", "部分支持", "websearch 可通过配置的独立提供方检索网页，默认不绑定托管服务。", "zig/engine/extensibility/harness/bundled/websearch/SKILL.md"],
]

const registries: Array<[string, readonly CommandRow[], string]> = [
  ["斜杠命令", slash, slashRegistry], ["CLI 命令路径", cli, cliRegistry], ["顶层选项", flags, cliRegistry],
]
const states: State[] = ["已支持", "部分支持", "未提供"]
const commands = registries.flatMap(([, entries]) => entries)
const supported = commands.filter(([, state]) => state === "已支持").length
const partial = commands.filter(([, state]) => state === "部分支持").length

export function Parity() {
  const [filter, setFilter] = useState("全部")
  const [query, setQuery] = useState("")
  const term = query.trim().toLowerCase()
  const matches = (state: State, fields: string[]) =>
    (filter === "全部" || filter === state) && fields.join(" ").toLowerCase().includes(term)
  const rows = features.filter(f => matches(f.status, [f.name, f.change, f.delta, f.entry, f.reason, f.scope, f.file, ...(f.related ?? []).map(([label]) => label)]))
  const workerRows = workers.filter(([name, state, behavior, module]) =>
    matches(state, [name, behavior, `zig/clients/rpc/${module}.zig`, "worker RPC"]))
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
      <p><a href="#tech/configuration">打开配置与实现手册 →</a> 查询默认值、配置位置、操作示例与底层流程。每项能力下方可跳到对应的完整说明。</p>
      <p>2026 年 12 月 14 日，基于 Pylon 264d773 的工作树，逐项对照 Prime Agent 35ca7fa 的命令注册表、Python 接口和终端交互。</p>
      <p>Prime 的 {slash.length} 个斜杠命令在 Pylon 中均有入口。加上 {cli.length} 条 CLI 路径和 {flags.length} 个顶层选项，共 {commands.length} 项，其中 {supported} 项已支持，{partial} 项部分支持。这个统计只覆盖命令入口，内部调度、协议和终端交互的差异列在下方。下方还可检索 {workers.length} 个 worker 请求和 {skills.length} 个同名内置技能。</p>
      <p className="links"><a href={primeRlm}>Prime 多代理接口</a><a href={slashRegistry}>Prime 斜杠命令表</a><a href={cliRegistry}>Prime CLI 注册表</a><a href={workerRegistry}>Prime worker 请求表</a><a href={codexReview}>Codex 审查任务源码</a><a href={claudeTransport}>Claude Agent SDK 调用 CLI 的源码</a></p>
    </header>
    <section className="section">
      <div className="parity-tools">
        <label>搜索能力、命令或参数 <input type="search" value={query} placeholder="/tree、--follow-up、factory…" onChange={e => setQuery(e.target.value)} /></label>
        <label>实现状态 <select value={filter} onChange={e => setFilter(e.target.value)}>
          {["全部", ...states].map(s => <option key={s}>{s}</option>)}
        </select></label>
        <span aria-live="polite">{rows.length} 项能力 · {commandCount} 个命令或选项 · {workerRows.length} 个 worker 请求 · {skillRows.length} 个技能</span>
      </div>
      {rows.length > 0 && <><h2>能力与实现边界</h2>
        <dl className="parity-list">{rows.map(f =>
          <div key={f.name}><dt>{f.name}<small>覆盖程度 · {f.status}</small><small>交付阶段 · {f.change}</small></dt>
            <dd><code>{f.entry}</code><p>{f.delta}</p><p>{f.reason}</p><p>{f.scope}</p>
              <p><a href={`#tech/workflows/${featureGuides[f.name] ?? "clients"}`}>配置与实现说明 →</a></p>
              <p><a href={sourceUrl(f.file)}><code>{f.file}</code></a> · <a href={f.reference}>上游依据 ↗</a>{f.related?.map(([label, url]) => <span key={label}> · <a href={url}>{label} ↗</a></span>)}</p></dd></div>)}</dl></>}
      {commandCount > 0 && <><h2>上游命令索引</h2>
        <p>左栏保留 Prime 的拼写，右栏给出 Pylon 入口和当前差异。CLI 示例省略可执行文件名 pylon-agent。源码路径以 Pylon 仓库根目录为起点。</p>
        {groups.filter(group => group.rows.length).map(group => <details key={group.name + searching} open={searching || undefined}>
          <summary>{group.name}（{group.rows.length}）</summary>
          <dl className="parity-list">{group.rows.map(([usage, state, mapping, file, line, source]) => <div key={usage}>
            <dt><code>{usage}</code><small>{state}</small></dt>
            <dd><p>{mapping}</p><p><a href={`#tech/workflows/${commandGuide(usage)}`}>操作与配置 →</a></p><a href={sourceUrl(file)}><code>{file}</code></a> · <a href={(source ?? group.source) + "#L" + line}>Prime 注册项 ↗</a></dd></div>)}</dl>
        </details>)}</>}
      {workerRows.length > 0 && <details key={"workers" + searching} open={searching || undefined}>
        <summary>Worker 请求与实现范围（{workerRows.length}）</summary>
        <p>通过 <code>pylon-agent rpc --prime --daemon</code> 发送请求。每行说明这一操作在本机的实际行为。协议字段、会话归属和跨进程恢复仍可能与 Prime 有差异。</p>
        <dl className="parity-list">{workerRows.map(([name, state, behavior, module, line]) => <div key={name}>
          <dt><code>{name}</code><small>{state}</small></dt>
          <dd><p>{behavior}</p><a href={workerRegistry + "#L" + line}>Prime 处理入口 ↗</a> · <a href={sourceUrl(`zig/clients/rpc/${module}.zig`)}><code>zig/clients/rpc/{module}.zig</code></a><p><a href="#tech/workflows/clients">协议字段、请求示例与控制器边界 →</a></p></dd>
        </div>)}</dl>
      </details>}
      {skillRows.length > 0 && <details key={"skills" + searching} open={searching || undefined}>
        <summary>上游内置技能（{skillRows.length}）</summary>
        <dl className="parity-list">{skillRows.map(([name, state, mapping, file]) => <div key={name}>
          <dt>{name}<small>{state}</small></dt><dd><p>{mapping}</p><a href={sourceUrl(file)}><code>{file}</code></a> · <a href={prime + "skills/" + name + "/SKILL.md"}>Prime 技能定义 ↗</a><p><a href="#tech/workflows/workspace">技能加载、可见性与调用 →</a></p></dd></div>)}</dl>
      </details>}
      {!rows.length && !commandCount && !workerRows.length && !skillRows.length && <p>没有匹配项。请换一个关键词或实现状态。</p>}
    </section>
  </article>
}
