import { Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

const repo = "https://github.com/Maidang1/pylon/blob/main/"
function Evidence({ paths }: { paths: string[] }) {
  return <p>实现与用例见 {paths.map((path, i) => <span key={path}>{i > 0 && "、"}<a href={repo + path}><code>{path}</code></a></span>)}。</p>
}

// 按使用目的列出当前工作区的 104 个 Prime worker 请求。参数来自各分派模块。
const workerGroups = [
  {
    title: "建立、观察和结束 worker",
    rows: [
      ["create", "建立根会话。name 命名，sessionPath 选 ID 或日志，cwd 选已存在目录。sessionDir 选独立存储，noSession 默认 false。推理、资源和自治参数见下节。重复 create 返回当前摘要。", "首次选择时生效。不能用 runtimeMetadata、parentSessionPath 或 boardPath 冒充子任务或 Factory 身份。"],
      ["attach / detach", "attach 接受 activeSessionId、clientId、connectionToken、capabilities、clientCapabilities、resumeCursor。clientId 默认 anonymous。detach 用同一客户端与 token 释放挂接、该客户端输入暂停及旁问。", "记录属于当前控制器。同 ID 的多个 token 只计一个客户端。attach 可观察运行中的根，已有附件不能用不同 activeSessionId 隐式切换。"],
      ["update_snapshot", "无专用参数。使日志持久化，读取原生队列，保存本控制器未发送的输入，返回 sessionFile、generation、queue、busy。", "持久 worker 写 rpc-queue.json。临时会话不落持久队列。"],
      ["kill / shutdown", "可带 rlmCloseReason。kill 默认归档树、停止内核、清空待发输入并取消调度。shutdown 保存未发输入、保留调度并关闭 stdio worker。daemonShutdown:true 可为被打断的回合停放续跑提示。", "只作用于选中的树。kill 的 replaced 原因保留普通调度，shutdown 原因进入保存路径。共享 pylond 和其他根继续运行。"],
    ],
    paths: ["zig/clients/rpc/lifecycle.zig", "zig/daemon/worker_close.zig", "docs/lifecycle-worker.md", "tests/lifecycle_worker.test.ts", "tests/attach_worker.test.ts", "tests/create_config_worker.test.ts"],
  },
  {
    title: "提交、等待与取消",
    rows: [
      ["prompt / prompt_and_wait", "message 为正文，可带 images[{type:'image',mimeType,data}]、admissionId。prompt 忙时须指定 streamingBehavior 为 steer 或 followUp。普通 prompt 在 turn.accepted 后确认。prompt_and_wait 等该回合收尾才回复。", "单次请求。前导 ! 保持文字。等待型调用要求空闲且无输入暂停。最终文本从消息事件或 get_last_assistant_text 获取。"],
      ["steer / follow_up", "message 和可选 images、admissionId。在模型步骤边界插入或留给下一轮。空闲时可直接开轮。", "属于所选会话。原生接收的部分与控制器尚未发送的部分分别管理。"],
      ["abort / abort_and_send_queued", "无专用参数。abort 中断并停放未投递输入。abort_and_send_queued 等当前回合结束后续发，把当前本地普通 steering 合成一轮。", "queueVisible:false 的恢复输入会撤回。原生已接收输入遵循 daemon 队列语义。"],
      ["wait_for_idle / wait_for_headless_completion", "timeoutMs 为非负整数，省略表示无限等待。waitForRlmQuiescence 默认 false，设为 true 同时等待可见子任务结束。超时返回 data.timedOut:true。", "idle 检查模型、用户 Bash、维护操作和待恢复动作。headless 额外报告自治计数、reason、gates、outstandingBackgroundJobs，后台数可能仍大于 0。"],
      ["abort_retry / retire_continuations", "abort_retry 只取消当前重试，覆盖退避和流式重试。retire_continuations 暂停当前持久目标。均无专用参数。", "观察 auto_retry_start/end 与目标状态。目标说明及调度保留，普通回合的自治续跑随该回合结束。"],
    ],
    paths: ["zig/clients/rpc/prime.zig", "zig/clients/rpc/completion.zig", "zig/clients/rpc/schedules.zig", "docs/rpc-compatibility.md", "tests/rpc_admission.test.ts", "tests/retry_worker.test.ts", "tests/autonomous.test.ts"],
  },
  {
    title: "读取、编辑和恢复输入队列",
    rows: [
      ["get_queue / clear_queue / abort_and_clear_queue / resume_queue", "get_queue 返回 steering、followUp 字符串数组。clear_queue 撤回用户输入，abort_and_clear_queue 同时中断。resume_queue 恢复停放输入。均无专用参数。", "清队列保留 inbox 唤醒。无消息时 resume_queue 报错，存在输入暂停时须先释放。变化通过 session_action_update 广播，其中第二条队列名为 followUps。"],
      ["mutate_queued_message", "lane 为 steering 或 followUp，index 是队列内零基索引，expectedText 必须匹配预览。mutation.type 为 replace/delete/move。replace 用 text、可选 lane 和 images。move 的 direction 是非零有符号偏移，交换两处位置。", "省略 images 保留旧图，[] 删除旧图。过期预览返回 success:true、status:'rejected'。结构错误返回 success:false。带控制器专属元数据的条目不能跨原生边界移动。"],
      ["set_steering_mode / set_follow_up_mode", "mode 为 one-at-a-time 或 all，两者默认 one-at-a-time。all 按批交付，普通 follow-up 以换行合并。", "当前控制器内存设置，后续交付时使用，不写通用 settings.json。自定义消息和 preparation 输入独立运行。"],
      ["acquire_session_input_pause / release_session_input_pause", "acquire 用 leaseKey 和可选 clientId，返回 pauseId。release 用 pauseId 和同一所有者。", "暂停本控制器未发输入。最后一份暂停释放后才允许自动发送。外来所有者不能释放，重连不恢复旧租约。"],
      ["cancel_prompt_admission", "admissionId 定位本控制器请求，cancelOwned 默认 false。true 撤回尚未发送的输入，或中断本控制器拥有的运行。返回 status 为 owned 或 unknown。", "admission ID 属于控制器。已经进入原生队列的条目用预览编辑接口处理。"],
      ["restore_actions", "snapshot.formatVersion 必须为 1，actions 每项需唯一非空 id、delivery、payload.kind:'turn' 和 text 或图片。next_turn_boundary 对应 steering，when_run_idle 对应 followUp。replace 默认 false，按顺序追加。", "可保留 preview、priority、queueKey、customMessage 和有限 executionPolicy。整批校验后提交。拒绝运行中回合、原生待发队列和已接受投递的重建。详见恢复示例。"],
    ],
    paths: ["zig/clients/rpc/queue.zig", "zig/clients/rpc/admission.zig", "zig/clients/rpc/restore_actions.zig", "docs/queued-messages.md", "docs/restore-actions-rpc.md", "tests/queued_messages.test.ts", "tests/restore_actions_rpc.test.ts"],
  },
  {
    title: "会话状态、历史和用量",
    rows: [
      ["get_state / get_connection_state / get_session_header / get_last_assistant_text", "无需专用参数。返回会话、模型、活动与队列状态，v3 投影头，或最近回答的 text。无回答时 text 为 null。connection state 另含 leafId、transport 等。", "读取当前附件。heartbeat 字段保持 null，具体任务用 heartbeat_get。头部没有创建时 Git 元数据。"],
      ["get_messages", "省略 page 读取当前显示历史。分页用 page.from:'start'|'end'、非负 limit，可带 after/until 或 before。historyLeafId 校验分支，capabilities:['elide_snapshot_images'] 省略工具图片。", "返回 firstEntryId、lastEntryId、more、historyLeafId。边界会调整以保持工具调用与结果完整。显示行 ID 不能用于树导航。"],
      ["get_session_messages", "roles 可用字面角色及 *、?，先过滤，再按 start、limit 切片。默认全部角色、start=0、全部剩余行。负 start 从末尾算，roles:[] 匹配零行。可传精确 sessionFile。", "返回 {index,id,message} 行和 total。仅读当前分支投影，sessionFile 不匹配即失败。"],
      ["get_session_stats / get_context_tree / get_session_context", "无专用参数。分别读消息和 token 计数、根及子树 ownUsage/totalUsage、当前显示消息和模型设置。", "input 与 cacheRead/cacheWrite 分开。未知价格计入 unpricedRequests，不推算账单。context.messages 不含全部原生隐藏条目或系统提示。"],
      ["get_semantic_edges", "可选 activeSessionId 选择读取目标，返回 edges[{source_request_id,target_request_id,type}]。", "从已提交请求记录还原续接、压缩、子任务调用/返回/取消。没有证据返回空数组，旧日志和 WebSocket 请求可能存在断点。"],
    ],
    paths: ["zig/clients/rpc/transcript.zig", "zig/clients/rpc/stats_rpc.zig", "zig/clients/rpc/edges.zig", "docs/stats_rpc.md", "docs/edges-worker.md", "tests/transcript_worker.test.ts", "tests/stats_rpc.test.ts", "tests/edges_worker.test.ts"],
  },
  {
    title: "模型、推理与请求策略",
    rows: [
      ["get_model_catalog / get_available_models", "catalog 的 refresh、waitForRefresh 默认 false，用于后台刷新或等待刷新。available 读取当前提供方目录。", "目录取决于已配置账号和提供方。offline 下 available 只有当前模型，offline 仍允许显式模型调用。"],
      ["set_model / cycle_model", "set 必填 provider、modelId。cycle 的 direction 仅 backward 表示向前一项，其余走下一项。少于两个候选返回 null。", "通过重新附加应用会话启动参数，要求可安全替换附件。切换提供方时丢弃上个提供方的启动 API key。"],
      ["set_thinking_level / cycle_thinking_level", "set 用 level，候选依模型能力决定，通用集合为 off/minimal/low/medium/high/xhigh/max。无推理等级时 cycle 返回 null。", "实际支持受模型约束。变更发 thinking_level_changed，后续请求使用新等级。"],
      ["set_service_tier", "serviceTier 为 auto/default/flex/priority/scale。部分提供方仅允许 auto、default。", "写当前会话 session_only 配置，发生变更才发 service_tier_changed。档位不保证账号可用。"],
      ["set_transport", "transport 为 auto（默认）、sse、websocket、websocket-cached。", "写 $PYLON_HOME/settings.json 顶层 transport，由 daemon 共享，下次请求生效。仅 Codex OAuth 路由使用 WS。偏好字段不代表最近实际传输。"],
      ["set_auto_compaction / set_auto_retry", "enabled 必须为布尔值，初始默认均为 true。", "更新当前执行设置并持久化到 $PYLON_HOME/rpc-settings.json，影响以后 Prime RPC/print，包括临时会话。"],
    ],
    paths: ["zig/clients/rpc/prime.zig", "zig/clients/rpc/model_catalog.zig", "zig/clients/rpc/transport.zig", "docs/rpc-model-catalog.md", "docs/transport-worker.md", "tests/rpc_model_catalog.test.ts", "tests/transport_worker.test.ts", "tests/rpc_compatibility.test.ts"],
  },
  {
    title: "命名、树导航与文件交换",
    rows: [
      ["rename / set_session_name / rename_saved_session", "name 去除两端空白后必须非空。rename 返回当前列表摘要，set_session_name 发名称变化事件。saved 还需 sessionPath。", "持久化命名。saved 路径须精确匹配同工作区日志，保持当前附件。"],
      ["new_session / switch_session", "new 无必填参数，拒绝任意 parentSession。switch 必填 sessionPath，可为 Pylon ID 或文件。", "成功后替换附件，失败保留旧附件。临时模式不能打开已保存会话。"],
      ["delete_saved_session", "sessionPath 必须是当前工作区存储中的绝对根日志路径。", "只删除未加载根及产物。success:true 后仍须看 data.ok。根 unlink 后的清理失败无法回滚，具体错误如 SessionDeletedButArtifactCleanupFailed。"],
      ["get_session_tree / get_user_messages_for_forking", "无专用参数。前者返回 flatNodes、leafId，后者返回可分叉的完整输入及 entryId。", "ID 来自 Pylon journal。条目预览和可编辑输入分开，任意工具中间节点不能成为切换目标。"],
      ["set_session_entry_label / navigate_tree / abort_branch_summary", "label 操作用 entryId、label，空白或 null 清除。navigate 用 targetId，可带 summarize（默认 false）、customInstructions、replaceInstructions、label。abort 无参数。", "用户节点移到输入前并返回 editorText，最终助手节点移到回合后。摘要明确开启才调用模型。标签存在 tree-labels.json，导航保留实时文件和内核。"],
      ["fork", "entryId 取自可分叉消息列表，复制到该原生回合之前。", "新会话、新内核。ID 必须匹配本地 turn，不复制正在运行的进程。"],
      ["export_html / export_jsonl / import_jsonl", "导出可带 outputPath，默认 ID.html 或 ID.jsonl，要求对应扩展名且目标不存在。导入必填 inputPath，可带 cwdOverride，listBranches/branchId/allBranches 三选一。", "HTML 使用原生导出。Prime JSONL 输出当前显示路径的 v3 消息链。无分支选项的 import_jsonl 走文件 resume，可复用受管副本，分支导入创建新副本。"],
    ],
    paths: ["zig/clients/rpc/prime.zig", "zig/clients/rpc/tree_rpc.zig", "zig/clients/rpc/deletion.zig", "docs/session-import.md", "docs/tree_rpc.md", "docs/deletion-worker.md", "tests/prime_branches.test.ts", "tests/tree_rpc.test.ts", "tests/deletion_worker.test.ts"],
  },
  {
    title: "资源、MCP 与工作区刷新",
    rows: [
      ["get_commands / get_resource_snapshot / get_system_prompt / get_tool_definition", "前三项无专用参数，读取已加载技能/模板、来源和系统提示。tool 必填 name，如 python_repl，未知名称返回空 data。", "读取现有配置，不调用模型。资源视图的 themes 和结构化 diagnostics 目前为空。Python SDK 方法不单独注册为模型工具。"],
      ["get_mcp_connections / set_mcp_static_token / remove_mcp_connection", "读取无参数。安装用 server、token，移除用 server。安装返回 verified、toolCount、error，验证失败仍可能已保存 token。", "只向受信任用户级 HTTP 注册安装凭据。凭据位于 mcp-oauth/<SHA256(server)>.json，0600，绑定完整端点。移除不删除服务定义。"],
      ["replace_acp_mcp_servers", "ownerId、servers 完整数组。HTTP 项用 type/name/url/headers，stdio 项用 type/name/command/cwd/args/env。[] 释放本方服务。", "会话内存配置，非空替换要求空闲和所有者匹配。stdio 须已有匹配 trust，HTTP 不读取本机凭据，不能覆盖已配置名称。"],
      ["reload", "无专用参数。发送 workspace.reload，必要时刷新模型目录。", "应用本地资源修改。TUI 键位和主题另由 TUI 在成功回复后重读，RPC 不控制终端键位。"],
    ],
    paths: ["zig/clients/rpc/resources_rpc.zig", "zig/clients/rpc/connections.zig", "zig/clients/rpc/daemon.zig", "docs/resources_rpc.md", "docs/connections-worker.md", "tests/resources_rpc.test.ts", "tests/connections_worker.test.ts"],
  },
  {
    title: "子任务、收件箱与自定义上下文",
    rows: [
      ["get_rlm_children / get_rlm_max_depth_status / set_rlm_max_depth", "前两项无专用参数。set 用非负 u32 maxDepth，global 默认 false。", "子任务由原生 RLM 创建。深度作用于当前会话，新子任务继承，global:true 另保存全局上限，检查 globalSaved/globalError。"],
      ["cancel_rlm_child / delete_rlm_subagent", "必填 childId，为当前根的直属任务句柄。", "cancel 停止运行，delete 退役已结束任务，返回 changed 的投影。历史和花费采用本机规则，没有独立删除花费账本。"],
      ["worker_deliver_message", "message 必填，可带 targetActiveSessionId、sender 元数据和 deliveryMode。只有 follow_up 选择后续队列，其余按 steer。", "投递选中根的持久 inbox，目标必须一致。最多 20 条未完成代理消息，每条至多 16,384 Unicode 码点。queued 与 delivered 都是投递回执。"],
      ["agent_messages_status / agent_messages_pause / agent_messages_resume / agent_messages_clear", "无专用参数。读取、暂停新代理邮件、恢复、清除未读代理邮件及唤醒。", "pause 保留已有邮件。clear 保留人工输入、心跳和 Bash 等其他 inbox 类别。"],
      ["append_custom_message / restore_next_turn / mark_anthropic_warning_shown", "append 用 message{customType,content,display?,details?}，display 默认 true。restore 用 messages 数组，下一次接受回合前按序消费一次。marker 无参数。", "custom 以用户级内容进入日志和上下文。display:false 只影响展示。内部通知保留给 daemon，warning 标记独立且幂等持久化。"],
    ],
    paths: ["zig/clients/rpc/daemon.zig", "zig/clients/rpc/delivery.zig", "zig/clients/rpc/custom.zig", "docs/session-controls.md", "docs/delivery-worker.md", "docs/custom-worker.md", "tests/rpc_session_controls.test.ts", "tests/delivery_worker.test.ts", "tests/custom_worker.test.ts"],
  },
  {
    title: "旁问、Bash、压缩和审阅",
    rows: [
      ["start_side_question / abort_side_question", "start 必填 sideQuestionId、question，可带 previousTurns[{question,answer}] 和 clientId。abort 使用相同 ID 与客户端。", "连接内独立请求，发累计 answer 的 side_question_event。Prime 每次使用传入历史，省略相当于空列表。Bash 与旁问不能同时占该连接。"],
      ["execute_bash / execute_bash_and_wait / abort_bash", "执行用 command，可带 runId、transient、excludeFromContext，后两项默认 false。execute 先确认启动再发 session_event 中的 bash_start/output/end。wait 返回 output、exitCode、cancelled、truncated。", "运行 consult.bash，遵循会话权限与 hooks。需交互审批时桥接端拒绝。transient 不保留结果，其余结果仅在该附件内保存，可一次进入下轮上下文。abort 只取消本连接 Bash。"],
      ["list_kernel_bash / tail_kernel_bash / kill_kernel_bash", "list 无参数，tail/kill 用 activityId，tail.lines 默认 50，允许 1–200。", "直接控制现存 PTC 内核登记的 rlm.bash 任务。killed:true 确认停止请求，轮询 status 确认结束。内核重启后旧 ID 失效。"],
      ["compact / abort_compaction / refine", "compact 可带 customInstructions。refine 可带 global（默认 false）、instructions，或 rollbackId 请求回退预览。abort 无参数。", "要求空闲。压缩完成后历史替换为摘要。refine 返回 proposals、requiresReview、appliedEdits:[]，实际应用仍由原生审阅确认。rollbackId 不能混用 instructions。"],
    ],
    paths: ["zig/clients/rpc/side_question.zig", "zig/clients/rpc/operations.zig", "zig/clients/rpc/kernel_bash.zig", "docs/side-questions.md", "docs/kernel-bash-rpc.md", "tests/side_questions.test.ts", "tests/kernel_bash_rpc.test.ts", "tests/rpc_compatibility.test.ts"],
  },
  {
    title: "持久调度、心跳与 Factory",
    rows: [
      ["cron_list / cron_add / cron_cancel", "list 可带 activeSessionId、includeInactive（默认 false）。add 必填 prompt、schedule。cancel 必填 jobId，可加 activeSessionId 消除歧义。", "写所属根的 long-tasks.json。支持 in/at、every/each 和 UTC 五段 cron。间隔至少 10 秒，Prime 一次性延迟只接受分/时/天。取消保留记录，不能 resume。"],
      ["heartbeats_list / heartbeat_manage / heartbeat_get / heartbeat_set / heartbeat_update", "list 可带 activeSessionId。manage 用 jobId、action=pause/resume/stop。get 读默认心跳。set 必填 prompt，schedule 默认 every 5m，deliveryMode 默认继承旧值或 steer。update 用 pause/resume/clear。", "要求重复调度。用户默认心跳、模型心跳有各自所有权。后台保存与恢复由原生任务引擎处理。"],
      ["factory_activity", "action 必填，无默认值，支持 library/list/runs/graph/peek/status/inspect/watch/node/overview/run/stop/resume。specId 选注册或库名，runId 选运行。node 的 specId 表示状态，entry/instance 必须成对。watch.timeoutMs 默认 0，范围 0–60000。", "读本地登记和报告。写操作要求所选根已开启 Factory 且内核运行。run 只接受当前会话注册的定义。overview 跨工作区内所有者只返回活动摘要。"],
    ],
    paths: ["zig/clients/rpc/schedules.zig", "zig/clients/rpc/factory_activity.zig", "docs/heartbeat.md", "docs/factory-activity-rpc.md", "tests/cron_rpc.test.ts", "tests/heartbeat_controls.test.ts", "tests/factory_activity_rpc.test.ts"],
  },
]

export const clients: Workflow = {
  slug: "clients",
  title: "从脚本、编辑器和协议客户端运行 Pylon",
  summary: "按调用方式选择 exec、原生 RPC、Prime worker、ACP 或 A2A。下面列出真实参数、配置作用域、完成信号和恢复边界，便于脚本判断请求是否真正完成。",
  sections: [
    { title: "先选择入口和配置作用域", body: <>
      <p>需要按字段查找配置时可打开<a href="#tech/configuration">配置字典</a>，本页按实际调用流程解释参数何时生效。</p>
      <table><thead><tr><th>命令</th><th>输入输出与用途</th></tr></thead><tbody>
        <tr><td><code>pylon-agent exec</code> / <code>-p</code></td><td>一次任务，拼接位置参数为一个提示，输出最后一段回答和退出码。</td></tr>
        <tr><td><code>exec --jsonl</code> / <code>--mode json</code></td><td>原生 JSONL，以 session.snapshot 开始，再输出本轮事件。</td></tr>
        <tr><td><code>pylon-agent rpc</code> / <code>--mode rpc --native</code></td><td>原生 NDJSON 控制器，直接收发 daemon 命令和事件。</td></tr>
        <tr><td><code>--mode rpc</code></td><td>第一条非空行选协议。type 含点走原生，其余走 Prime，之后固定。</td></tr>
        <tr><td><code>rpc --prime</code> / <code>rpc --prime --daemon</code></td><td>Prime 平铺请求与事件。daemon 适配模式提供下列 104 个 worker 请求及持久调度。</td></tr>
        <tr><td><code>--mode json --prime -p "一" "二"</code></td><td>同一会话顺序执行两个提示，输出 Prime v3 头及 agent 事件。text 模式只输出最后回答，--prime 紧跟 json/text。</td></tr>
        <tr><td><code>pylon-agent acp</code> / <code>--mode a2a</code></td><td>分别给编辑器提供 ACP stdio 和给 HTTP 客户端提供 A2A 任务接口。</td></tr>
      </tbody></table>
      <Example>{`pylon-agent --cwd ./project --provider responses --model my-model exec "检查改动"
pylon-agent --no-session exec "解释这个目录"
pylon-agent --session-dir ./history rpc --prime --daemon`}</Example>
      <p><code>--cwd</code> 默认当前目录。<code>PYLON_HOME</code> 默认 <code>~/.pylon</code>，socket 默认 <code>$PYLON_HOME/pylond.sock</code>，可用 <code>PYLON_SOCK</code> 或 <code>--daemon-socket</code> 选择。<code>--session-dir DIR</code> 在 DIR 中使用独立 socket 和会话存储，仍共享用户配置。<code>--no-session</code> 开临时 daemon，正常退出清理临时历史，工作区文件修改仍真实保留。它与 session-dir、恢复已有会话和 CLI 的 Prime --daemon 互斥。worker 的首次 create 可单独使用 noSession。</p>
      <p><code>--provider</code>、<code>--model</code>、<code>--api-key</code>、<code>--thinking</code> 作为本次启动覆盖传到 daemon，不改提供方配置或会话头。已有 daemon 也会收到覆盖，同一根的客户端共享有效设置。之后普通附加到空闲会话会回到保存配置。<code>--system-prompt</code> 替换基础提示，重复 <code>--append-system-prompt</code> 顺序追加。<code>--skill</code>、<code>--prompt-template</code> 指定资源，<code>--no-skills</code>、<code>--no-prompt-templates</code>、<code>--no-context-files</code> 关闭对应自动发现。<code>--offline</code> 关闭目录发现和自动 OAuth 刷新，显式模型调用仍会联网。</p>
      <Evidence paths={["zig/clients/cli/main.zig", "zig/clients/cli/launch.zig", "zig/clients/cli/rpc.zig", "zig/clients/shared/paths.zig", "docs/launch-options.md", "tests/launch_options.test.ts"]} />
    </> },
    { title: "exec 如何判断一轮已经结束", body: <>
      <Example>{`printf '%s' '列出最近一次提交涉及的模块' | pylon-agent exec --jsonl -
pylon-agent exec --session SESSION_ID "继续检查"
pylon-agent exec --output-schema ./answer.schema.json -o ./answer.json "给出检查结果"
pylon-agent session status --json`}</Example>
      <p>没有位置提示且 stdin 为管道，或提示仅为 <code>-</code> 时读取 stdin。空提示失败。<code>--session ID|PATH</code>、<code>--resume</code>、<code>--continue</code>、<code>--fork</code> 只能选一个来源。默认新建持久会话，<code>--ephemeral</code> 只开临时新会话。目标忙碌时直接失败。成功为 0，失败为 1，SIGINT 或 interrupted 为 130。普通 exec 拒绝交互审批，取消模型问答请求。</p>
      <table><thead><tr><th>本轮选项</th><th>默认、作用与边界</th></tr></thead><tbody>
        <tr><td><code>--jsonl</code> / <code>--json</code></td><td>默认关闭。逐行输出快照和本轮事件，诊断写 stderr。</td></tr>
        <tr><td><code>--output-schema FILE</code></td><td>默认无。读取至多 4 MiB 的 JSON 对象并交给提供方。客户端检查最终回答能解析成 JSON，不独立做完整 schema 校验。</td></tr>
        <tr><td><code>-o FILE</code> / <code>--output-last-message FILE</code></td><td>默认无。成功时写最后回答，可覆盖现有文件。失败不写。</td></tr>
        <tr><td><code>--search</code> / <code>PYLON_WEB_SEARCH=1</code></td><td>默认关闭，针对本轮启用搜索。要求 daemon 支持 turn_options。</td></tr>
        <tr><td><code>--gate COMMAND</code></td><td>默认无。附加本轮验证命令，与 autonomous 同用时须改为 --autonomous-gate。</td></tr>
        <tr><td><code>--subagent-effort</code></td><td>off/low/medium/high，默认未指定，保持原提示不追加委派等级。只允许新会话，恢复时拒绝覆盖。</td></tr>
      </tbody></table>
      <p><code>streaming.turn</code> 经 <code>Connection.snapshot</code> 创建或附加，记下 session ID 后提交 prompt。接收循环先筛会话，再将 accepted 前抢先抵达的事件存入 <code>pending</code>。<code>TurnState.observeAlloc</code> 在 llm.usage 时清空上一步回答，在 llm.text_done 时替换文字，所以文本模式输出最后模型步骤。普通根会话的前导 <code>!</code> 可触发直接执行路径，启用 schema、search、gate 或 autonomous 时按 literal 提交。</p>
      <Sequence id="exec-status" n={1} lanes={["调用脚本", "streaming.turn", "pylond"]} steps={[
        [0,1,"exec --session ID"],[1,2,"snapshot → attach/create"],[2,1,"session.snapshot"],[1,2,"prompt.submit"],[2,1,"turn.accepted → 消费 pending"],
        [2,1,"turn.finished → 记录 outcome"],[2,1,"daemon.status → 确认交接"],[1,0,"输出回答与退出码"],
      ]} caption="快照确定会话，accepted 确定提交边界，finished 给出结果，随后 status 确认执行槽位释放或交给下一项。后续任务已经 running 时，本次 exec 也可结束。" />
      <Evidence paths={["zig/clients/cli/streaming.zig", "zig/clients/cli/streaming_factory.zig", "zig/clients/shared/client.zig", "tests/cli.test.ts", "tests/turn_harness.test.ts"]} />
    </> },
    { title: "原生 RPC 的信封、审批和 EOF", body: <>
      <p>运行 <code>pylon-agent rpc</code> 后，每行写一个 JSON 对象。连接已选择启动工作区，先创建或附加会话，再发下一条命令。下面的 ID 需替换成实际回复中的值。</p>
      <Example>{`{"type":"session.create","payload":{"title":"检查脚本"}}
{"type":"prompt.submit","payload":{"text":"检查当前目录","literal":true}}
{"type":"approval.resolve","payload":{"call_id":"来自 approval.request","decision":"reject"}}
{"type":"question.resolve","payload":{"call_id":"来自 question.request","answer":null}}`}</Example>
      <p>输出信封为 <code>{"{type, session_id, seq, payload}"}</code>。直接回复 seq=0，回放与异步事件共用 stdout。按会话和 call_id 关联审批与问答。原生桥保留审批给调用方处理，项目 MCP 信任由 <code>mcp.trust</code> 决定。可选顶层 version 目前只接受 1，payload 存在时必须是对象，没有 payload 时允许使用顶层字段。畸形输入退出 1。</p>
      <p><code>cli/rpc.serve</code> 在 EOF 发送随机 request_id 的 <code>rpc.flush</code>，等匹配 <code>rpc.flushed</code> 后退出。此屏障只覆盖此前同步处理。获取模型结果需保持 stdin 打开，至少读到本轮 <code>turn.finished</code>，涉及后续交接时还需观察 status。连接断开报错退出 1，持久任务由 daemon 继续持有，可按 ID 重附加回放。</p>
      <Evidence paths={["zig/clients/cli/rpc.zig", "zig/core/protocol/commands.zig", "zig/core/protocol/wire.zig", "docs/rpc-compatibility.md", "tests/cli.test.ts"]} />
    </> },
    { title: "Prime worker 的请求格式与 104 项分类", body: <>
      <Example>{`pylon-agent rpc --prime --daemon

{"id":"new","type":"create","name":"代码检查"}
{"id":"p1","type":"prompt","message":"说明当前改动"}
{"id":"wait","type":"wait_for_idle","timeoutMs":5000,"waitForRlmQuiescence":true}`}</Example>
      <p>请求字段平铺，响应回显 id、command、success，错误在 error，有返回值时放 data。缺失或 null ID 会省略，没有返回值会省略 data，实际空结果可为 null。普通 prompt 的确认只表示已接受，还要消费 message_start/update/end、工具事件、turn_end 和 agent_end。提供方失败可能在助手消息的 stopReason=error 和 errorMessage 中。Prime 解析错误返回 parse 失败，继续处理下一行。</p>
      <Example>{`{"type":"command","id":"outer-1","protocol":{"name":"prime-agent.daemon","version":7},"clientId":"editor","command":{"type":"get_state"}}`}</Example>
      <p>协议信封要求外层字符串 id 和 <code>prime-agent.daemon</code> 的 <strong>version=7</strong>，回复使用外层 ID。当前 <code>daemon.unwrap</code> 实际校验等于 7，不能根据错误文案里的 “or newer” 推断接受未来版本。大多数 worker 请求作用于已选根，可选 activeSessionId 用于校验。首次指定可选根，已有附件需显式 switch_session。</p>
      <p>以下按目的覆盖当前分派中的 104 个 worker 请求。每行给出必填字段、默认行为、作用范围与主要边界。各组附对应源码、参数文档和定向测试路径。</p>
      {workerGroups.map(group => <div key={group.title}>
        <h3>{group.title}</h3>
        <table><thead><tr><th>请求</th><th>目的与参数</th><th>作用范围、持久化与边界</th></tr></thead><tbody>{group.rows.map(([name, fields, scope]) => <tr key={name}><td><code>{name}</code></td><td>{fields}</td><td>{scope}</td></tr>)}</tbody></table>
        <Evidence paths={group.paths} />
      </div>)}
    </> },
    { title: "create、attach 和重连如何配置", body: <>
      <Example>{`{"id":"new","type":"create","name":"检查器","cwd":"/absolute/project","thinking":"high","subagentEffort":"medium","appendSystemPrompt":["保留公共接口"],"skills":["./review/SKILL.md"],"autonomous":{"enabled":true,"maxContinuations":3,"maxTurns":12,"maxTokens":80000,"timeoutMs":1800000,"gates":{"commands":["bun test"],"maxRetries":3,"timeoutMs":300000},"subagentKeepAliveMs":1500000}}
{"id":"view","type":"attach","clientId":"editor","connectionToken":"tab-1","capabilities":["attach_snapshot","event_sequence","slim_attach","windowed_snapshot"]}
{"id":"older","type":"get_messages","page":{"from":"end","limit":20}}`}</Example>
      <p>create 中的 provider、model、apiKey、thinking 省略时继承启动/已配置选择，systemPrompt 替换基础提示，appendSystemPrompt 是字符串数组，skills 与 promptTemplates 是路径数组，相对 cwd 解析且文件必须存在。未设 autonomous 时保留启动设置，显式 enabled=false 关闭。启用后上例数字就是默认限制，gates.commands 默认空，continuationPrompt 默认无覆盖。这些选项在首次建立 worker 时应用，重复 create 不重新配置当前根。</p>
      <p>attach 默认协商 attach_snapshot 与 event_sequence。slim_attach 移除重复的顶层 state/messages，数据位于 snapshot。windowed_snapshot 默认取最近 512 行并调整工具配对边界，historyBeforeEntryId 可用于 page.before，snapshot.state.leafId 可传为 historyLeafId。chunked_snapshot 使用后续 begin/chunk/end 帧传输，目标每块 512 KiB。elide_snapshot_images 只省略工具图片数据，用户图片保留。</p>
      <p>resumeCursor 携带 generation 与 sequence。代际改变、游标超前或所需事件已无法回放时返回 unavailable 和原因，客户端采用新 snapshot。当前实现没有跨控制器重启的可靠事件重放缓冲。窗口限制应用在原生回放完成之后，控制器内存仍持有整份恢复历史。</p>
      <Evidence paths={["zig/clients/rpc/lifecycle.zig", "zig/clients/rpc/create_config.zig", "zig/clients/rpc/transcript.zig", "zig/core/protocol/autonomous.zig", "docs/lifecycle-worker.md", "tests/attach_worker.test.ts", "tests/transcript_worker.test.ts"]} />
    </> },
    { title: "队列持久化、恢复和退出的区别", body: <>
      <Example>{`{"id":"hold","type":"acquire_session_input_pause","leaseKey":"editor"}
{"id":"next","type":"follow_up","message":"运行定向测试","admissionId":"tests-1"}
{"id":"save","type":"update_snapshot"}

# 结束旧控制器后，用返回的真实会话 ID 重开
pylon-agent rpc --prime --daemon --session SESSION_ID
{"id":"check","type":"get_queue"}
{"id":"resume","type":"resume_queue"}`}</Example>
      <p>原生已接收输入写在会话产物目录的 <code>queued-prompts.json</code>。持久 Prime worker 尚未发送的 steering/follow-up、图片和 admission ID 写 <code>rpc-queue.json</code>。后者在接受未发输入前取得独占文件锁，另一写入者需要重附加以读取已经出现的检查点。队列排空后释放锁。二者重启恢复都停放，重新连接本身不提交提示。</p>
      <Example>{`{"id":"park","type":"abort"}
{"id":"restore","type":"restore_actions","snapshot":{"formatVersion":1,"actions":[{"id":"review-1","delivery":"when_run_idle","payload":{"kind":"turn","text":"检查最近改动"}}]}}
{"id":"show","type":"get_queue"}
{"id":"go","type":"resume_queue"}`}</Example>
      <p>此恢复示例用于空闲会话。运行中先等待 abort 的 agent_end 再 restore。默认追加，replace=true 显式替换本地两条队列，不能覆盖 daemon 已保存的输入或内部通知。priority 可为 pinned/user/background，queueKey 可随检查点保存，用户编辑会去掉原键与 preview。校验失败保留原队列、附件和暂停状态。已执行一半的模型请求、外部工具副作用和已接受投递无法由此重建。</p>
      <p>Prime EOF 先完成明确的 prompt_and_wait、idle 等等待回复，再退出并取消本控制器发起的残余回合。观察者退出不会取消原始客户端的工作。临时和普通非 daemon Prime 的本地队列随进程结束。需要停整个所选 worker 树时显式使用 shutdown 或 kill，并根据上一节确认是否保留调度与待发输入。</p>
      <Evidence paths={["zig/clients/rpc/lifecycle.zig", "zig/clients/rpc/prime.zig", "zig/engine/session/steering_queue.zig", "docs/lifecycle-worker.md", "docs/restore-actions-rpc.md", "tests/lifecycle_worker.test.ts", "tests/rpc_admission.test.ts"]} />
    </> },
    { title: "ACP 编辑器如何打开和接回会话", body: <>
      <p>把编辑器的 agent 启动命令设为 <code>pylon-agent acp</code>，启动环境使用所选 PYLON_HOME 和 socket。适配器通过 stdio 提供 ACP v1，一个进程可复用多个独立会话连接。没有另一个 ACP 配置文件。</p>
      <Example>{`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":1}}
{"jsonrpc":"2.0","id":2,"method":"session/new","params":{"cwd":"/absolute/project","mcpServers":[]}}
{"jsonrpc":"2.0","id":3,"method":"session/load","params":{"cwd":"/absolute/project","mcpServers":[],"sessionId":"替换为已保存的 ID"}}`}</Example>
      <p>new 和 load 的 cwd 必须是绝对目录，mcpServers 字段必填，可为空数组或 null。目前非空 mcpServers 和 additionalDirectories 会被拒绝，需用本地 Pylon MCP 配置。Prime 的 replace_acp_mcp_servers 是另一接口，不能据此推断 ACP new/load 已支持临时服务。初始化声明图片、嵌入内容、load、list、close。文本、PNG/JPEG/GIF/WebP 图片与支持的 resource 可组成提示，原生视频和音频输入不支持。</p>
      <p><code>Bridge.open</code> 先建会话状态，<code>Bridge.poll</code> 完成连接、工作区选择、attach 和快照核对。load 的回放先缓存在 replay，确认 session ID、工作区 realpath 和空闲状态后才发给编辑器。失败打开不会混入其他会话历史，断线后用 session/load 重连。</p>
      <Figure n={2} width={720} height={205} label="历史回放和实时输出经过原生 ACP 映射后进入编辑器消息流" caption="acp_protocol.update 根据 replay 参数区分完整历史与实时增量。工具开始和结束用相同调用 ID 配对。">
        <Box x={18} y={22} width={220} name="历史 · llm.text_done" detail="一条完整回答" />
        <Box x={18} y={125} width={220} name="实时 · llm.text_delta" detail="一个文本增量" />
        <text x="335" y="48" textAnchor="middle" className="d-label">update · replay=true</text>
        <text x="335" y="151" textAnchor="middle" className="d-label">update · replay=false</text>
        <path d="M238 58 H401 V101 H474 M238 162 H401 V101" className="d-line" />
        <Box x={475} y={70} width={226} name="agent_message_chunk" detail="session/update 发给编辑器" active />
      </Figure>
      <Example>{`daemon   ptc.exec_start    {id: "py-1", code: "print(42)"}
ACP      tool_call         {toolCallId: "py-1", status: "in_progress"}
daemon   ptc.exec_end      {id: "py-1", ok: true, stdout: "42"}
ACP      tool_call_update  {toolCallId: "py-1", status: "completed"}`}</Example>
      <p>审批转成 session/request_permission，call_id 放进 toolCallId 并附路径、命令或 diff。明确 allow 才回传允许，其他答复按拒绝处理。generation 防止旧审批回应落入新回合。session/cancel 中断本会话，session/close 释放连接并中断该编辑器仍在运行的提示。忙会话不能再接受新 prompt，回合回复等 outcome 与执行状态收尾。</p>
      <Evidence paths={["zig/clients/acp/acp.zig", "zig/clients/acp/acp_protocol.zig", "zig/clients/acp/acp_tests.zig", "tests/cli.test.ts"]} />
    </> },
    { title: "A2A 用 HTTP 接入任务", body: <>
      <Example>{`pylon-agent --provider responses --model my-model --mode a2a --a2a-port 0

# 向启动输出的地址 POST /，携带 Authorization: Bearer <token>
# Content-Type: application/json 和 A2A-Version: 1.0
{"jsonrpc":"2.0","id":1,"method":"SendStreamingMessage","params":{"message":{"messageId":"review-1","role":"ROLE_USER","contextId":"review","parts":[{"text":"总结当前改动"}]}}}`}</Example>
      <table><thead><tr><th>启动字段</th><th>默认与生效方式</th></tr></thead><tbody>
        <tr><td><code>--a2a-host</code> / <code>--a2a-port</code></td><td>127.0.0.1 / 7800，启动时绑定。port=0 让系统分配。</td></tr>
        <tr><td><code>--a2a-max-contexts</code></td><td>64，正整数，限制本服务生命周期内跨客户端的 context 数。</td></tr>
        <tr><td><code>--a2a-public-url</code></td><td>默认由 Host 构造，仅设置公开 HTTP(S) 地址，不自动开启 TLS 或反向代理。</td></tr>
        <tr><td><code>--a2a-clients FILE</code></td><td>默认一个隐式客户端，文件为客户端名到唯一非空 bearer token 的 JSON 映射。</td></tr>
        <tr><td><code>PYLON_A2A_TOKEN</code></td><td>单客户端 token，兼容 PRIME_AGENT_A2A_TOKEN。未配置时生成并写 home 下 a2a-token-&lt;port&gt;-&lt;address&gt;，0600，退出清理生成文件。</td></tr>
      </tbody></table>
      <p>GET <code>/.well-known/agent-card.json</code> 公开且支持 ETag，其余请求需 bearer，带 Origin 的请求拒绝。正文上限 4 MiB，要求 JSON-RPC id 与 A2A 1.0 版本头或查询参数。文本 parts 用换行拼接，输出为 text/markdown。全局 provider/model 等参数放在 --mode a2a 前，临时运行用前置 --no-session，不能同时使用 resume、continue、fork。</p>
      <p>SendMessage 默认等待完成，configuration.returnImmediately=true 提前返回快照。SendStreamingMessage 和 SubscribeToTask 返回 SSE，GetTask 按 id 查询，ListTasks 可按 contextId、status、statusTimestampAfter 过滤并以 pageToken 翻页，pageSize 默认 50，允许 1–100。CancelTask 对排队任务立即取消，对运行任务等待停止与后台工作收尾。historyLength 控制返回历史，acceptedOutputModes 校验输出类型。</p>
      <p>每个客户端与 contextId 对应独立本地会话，每条 messageId 开一项任务。同 context 串行，跨 context 可并行。断开 SSE 不取消工作，应等 terminal status 或再查 GetTask。artifactUpdate.append 追加正文，lastChunk=true 用完整回答替换临时文字。服务最多保留 512 个活动任务、每 context 32 个排队任务及最近 256 个终态任务，消息另受 64 MiB 预算限制。</p>
      <p>会话 journal 使用本地持久化，但 context 映射与任务表随 A2A 进程重启丢失。任务可见性按客户端隔离，文件和系统账号仍共享。审批自动拒绝，交互问题取消。当前 A2A 完成判断依赖 turn outcome、槽位交接及后台任务列表，没有接入 Prime admission ID 或独立 quiescence 协议，也不合成额外子任务通知回合。</p>
      <Evidence paths={["zig/clients/a2a/config.zig", "zig/clients/a2a/server.zig", "zig/clients/a2a/tasks.zig", "zig/clients/a2a/daemon.zig", "docs/a2a.md", "tests/a2a.test.ts"]} />
    </> },
    { title: "检查 daemon 与仍需注意的边界", body: <>
      <Example>{`pylon-agent daemon status --json
pylon-agent daemon logs --lines 50
pylon-agent daemon restart`}</Example>
      <p>status 直接打开已有 socket，发 config.get 并在 1.5 秒内等待 config.snapshot，不启动 daemon。inspectPid 读取 <code>&lt;socket&gt;.pid</code>，用 ps 核对进程名和运行时长。socket 可响应报告 running，socket 和 PID 文件均不存在报告 stopped，其余报告 unreachable。JSON 保留 socket.detail、process、pid_file、log_path，只有可响应时退出 0。</p>
      <p>logs 默认读取最后 100 行，--lines 为正整数。默认文件 <code>$PYLON_HOME/pylond.log</code>，可用 <code>PYLON_DAEMON_LOG</code> 在启动时更换，缺文件会报真实路径。restart 会停止核对到的本机 daemon 并重新连接。TUI 的 /logs 可查看当前 journal 与 artifacts 位置。安装版本与运行进程应分别核对。</p>
      <p>104 项分派覆盖仍受本地实现约束。worker create 只创建根，树导航沿本机 journal，外部导入不会复活 Python 进程。连接租约和事件游标属于控制器，A2A 任务表属于服务进程。资源目录、模型用量和语义边只返回已有证据，未知价格与历史缺口不会补造。需要交互审批的自动化应使用原生 RPC 或 ACP。Prime 和 A2A 会返回拒绝结果。</p>
      <Evidence paths={["zig/clients/cli/host.zig", "zig/clients/shared/logs.zig", "docs/host-management.md", "docs/rpc-compatibility.md", "docs/prime-agent-parity.md", "tests/daemon_diagnostics.test.ts", "tests/rpc_compatibility.test.ts"]} />
    </> },
  ],
  files: ["zig/clients/cli/streaming.zig", "zig/clients/cli/rpc.zig", "zig/clients/rpc/prime.zig", "zig/clients/rpc/daemon.zig", "zig/clients/rpc/lifecycle.zig", "zig/clients/acp/acp.zig", "zig/clients/a2a/a2a.zig", "docs/rpc-compatibility.md", "tests/cli.test.ts", "tests/lifecycle_worker.test.ts"],
}
