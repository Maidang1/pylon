# pylon 核心设计文档

> **定位**：基于 **OpenTUI 原生模块 + Zig 0.17.1** 构建的终端编程 Agent，融合 **Claude Code 风格的 TUI 交互体验** 与 **PTC-First（Programmatic Tool Calling）架构**。

---

## 1. 设计目标与核心原则

1. **PTC-First（代码即工具编排）**：模型只有一个工具 `python_repl`。每次调用在会话专属的常驻 Python 内核中执行，变量跨调用保留；文件、搜索、编辑、Shell、子 Agent、Skills、MCP 工具通过预导入的 Host SDK（`fs`、`edit`、`search`、`sh`、`rlm`、`harness`、`skills`、`mcp`、`McpToolError`）由 Zig 宿主执行。
2. **真正的 Agent Loop**：模型 → `python_repl` 调用 → 执行结果作为 `function_call_output` 回传 → 模型 …，直到模型不再调用工具（或达到步数上限 / 用户中断）。对话历史由 daemon 自己维护（不依赖 `previous_response_id`），因此可以真正压缩。
3. **统一权限门**：所有有副作用的 host tool（含非只读 MCP 工具调用 `Effect.mcp`）都经过同一个 `Policy.check(...)`，文件操作一律做 workspace jail。
4. **Daemon 持久化（`pylond`）**：引擎、会话、内核与工作区级 MCP 连接托管在守护进程中，TUI 随时 attach / detach。
5. **RLM 子 Agent**：`await rlm.gather(...)` / `rlm.spawn(...)` 创建子会话，运行完整的 agent loop，有并发与深度上限；`context: fork` 的 Skill 也复用该调度器派生子 Agent。
6. **Continual Harness & MCP**：`AGENTS.md`、用户 Memory、Skills 索引（8KB 上限）与 MCP 工具索引（6KB 上限）注入每次调用的 system prompt；支持 Claude Code 兼容的多来源 `SKILL.md` 与 4 级可见性（`auto`/`manual`/`model`/`off`）、stdio / Streamable HTTP MCP 客户端、以及 `/refine` 提案（校验 YAML frontmatter 后按 id 应用）。

---

## 2. 目录结构

```text
zig/
├── main.zig                 # 入口：参数、信号（TERM/INT/HUP 优雅退出）、有序关机
├── runtime.zig              # 进程级共享状态：配置(0600 落盘)、TaskGroup、各子系统
├── util/tasks.zig           # TaskGroup：所有工作线程受追踪，关机时全部 join
├── protocol/frames.zig      # NDJSON 信封、JsonObject 构建器、session id 校验
├── daemon/server.zig        # Unix socket、单实例检查、每连接有界发送队列 + writer 线程、命令路由
├── session/
│   ├── session.zig          # Session：history / 内核 / 取消令牌 / seq / 审批队列 / 事件发布
│   ├── manager.zig          # 加载 / 创建 / 子会话 / "latest" 解析 / 级联中断
│   ├── store.zig            # 目录布局、sessions/index.json
│   ├── journal.zig          # 树形会话文件：解析、路径、追加、尾行修复
│   ├── rewind.zig           # turn、撤销 / 重做、pending.json 前滚
│   └── shadow_git.zig       # 工作区文件快照（独立 bare 仓库）
├── agent/loop.zig           # Agent loop、自动/手动 compact、/refine
├── llm/
│   ├── responses.zig        # Responses API 流式客户端（按 call_id 收集并行调用、usage、可中断）
│   └── sse.zig
├── policy/policy.zig        # 权限判定 + workspace 路径解析（含符号链接）
├── ptc/
│   ├── bridge.zig           # Python 内核进程管理与 RPC（崩溃重启、SIGINT 中断、host call 线程上限）
│   ├── tools.zig            # Host tool 实现（全部经过权限门）
│   ├── shell.zig            # 进程组 + 超时 + 输出上限 + 可取消的命令执行
│   └── diff.zig             # 带上下文的 unified diff
├── rlm/scheduler.zig        # 子 Agent 与后台 shell 任务
├── mcp/                     # MCP 客户端（JSON-RPC 2.0、stdio、Streamable HTTP、工作区注册表）
└── harness/
    ├── harness.zig          # AGENTS.md / Memory / refine 提案（frontmatter 校验）
    └── skills.zig           # 多来源 Skill 发现、frontmatter 解析、可见性合并、渲染与 8KB 索引
python/ptc_worker/           # 常驻 Python 内核（runtime.py、rpc.py、sdk/{fs,edit,search,sh,rlm,harness,skills,mcp}.py）
zig/tui/                     # pylon-tui，负责终端生命周期、输入编辑、时间线与交互面板
zig/cli/                     # 原生非交互 CLI、ACP、RPC、管理命令与 trace viewer
zig/cli_main.zig             # pylon-agent 入口，交互模式直接替换进程为 pylon-tui
zig/client{,_paths}.zig      # CLI NDJSON 连接和 CLI/TUI 共享 daemon 生命周期
```

---

## 3. 进程与线程模型

```text
OpenTUI Client ──Unix socket (NDJSON)──▶ pylond ──stdin/stdout NDJSON──▶ python3 runtime.py（每个会话一个）
```

* **每个会话一个 Python 内核**，进程组独立（终端 ^C 不会波及；停止时整组 kill）。内核惰性启动，崩溃后下次执行自动重启并发出 `ptc.kernel_started{restarted:true}`；其 stderr 尾部会附在失败结果中。
* **Python 变量的持久范围**：每轮结束后按变量快照到 `session-artifacts/<id>/kernel-state.dill`；内核崩溃或 daemon 重启后，下次执行时从快照恢复（revive），不可序列化的变量会被跳过并告知模型。`/clear` 新建会话，不继承变量。
* **协议隔离**：Python 启动时把协议管道 dup 到私有 fd，fd 0 指向 `/dev/null`，fd 1 重定向到 fd 2。用户代码或子进程写 fd 1 不会破坏协议帧，读 stdin 也不会抢走帧。
* **线程**：每连接一个 reader 线程和一个 writer 线程，每个 turn 一个线程，每个 host call 一个线程（每个内核最多 16 个），全部由 `TaskGroup` 追踪。广播只把帧放入客户端队列，不在锁内做网络 I/O；客户端积压超过 64MB 时断开该客户端。
* **关机顺序**：停止 accept → 断开客户端 → 中断所有会话（中止 LLM 流、拒绝待审批、取消 host call）→ kill 后台任务 → 停止内核 → join 所有线程 → 释放。

---

## 4. Agent Loop（`agent/loop.zig`）

1. 写入 `user.message` 事件，把 user item 追加到 history。
2. 每轮模型调用按以下顺序执行，直到模型结束工具调用、用户中断或请求失败。
   * history 超过 `AUTO_COMPACT_BYTES`（400KB）时先自动 compact；
   * 用 AGENTS.md + Memory + Skills 索引构建 instructions，发起流式请求（`store:false`，`parallel_tool_calls:true`）；
   * 文本 / 推理增量实时推送；最终文本写入 history 并发出 `llm.text_done`，同时发出 `llm.usage`；
   * 所有 function call 先写入 history，再逐个执行并写入对应的 `function_call_output`。中断时剩余调用也会写入"未执行"输出，保证每个调用都有配对；
   * 本步没有调用工具即结束。
3. `!<python>` 前缀会绕过模型，直接在内核执行。
4. 同一会话同一时刻只允许一个 turn / compact / refine（`Session.tryBegin`）。

**中断**（`stream.interrupt` / Esc）：触发取消令牌（shutdown LLM socket）→ 向内核发 SIGINT（变为 `KeyboardInterrupt`，同步 host call 在等待时也能被打断）→ 取消该内核所有进行中的 host call（kill 其 shell 进程组）→ 唤醒审批等待 → 级联到前台子 Agent。

---

## 5. 协议（NDJSON）

每帧：`{type, session_id, seq, payload}`。`seq` 按会话递增，落盘事件的 `seq` 就是它在会话文件中的 entry id，daemon 重启后从会话文件恢复。直接回复（不属于会话事件流）使用 `seq: 0`。

**命令（TUI → Daemon）**：除 `session.*` 与 `config.*` 外，都作用于该连接 attach 的会话（未 attach 时自动 attach `latest`）。

| `type` | 说明 |
| :--- | :--- |
| `session.create {title, session_id?}` / `session.attach {session_id\|"latest"}` / `session.list {query?, scope?}` | 会话管理；`session_id` 仅允许 `[A-Za-z0-9_-]{1,64}`；`/clear` 即 `session.create` |
| `session.undo {turn_id?, restore_files?, include_unattributed?, kill_bg?}` / `session.redo` / `turn.list` | 撤销 / 重做（对话、内核快照、工作区文件一起回退），见 `docs/persistence-design.md` |
| `prompt.submit {text}` | 运行一个 turn（会话忙时拒绝） |
| `stream.interrupt` | 中断当前 turn |
| `approval.resolve {call_id, decision: allow\|always\|reject, feedback?}` | 审批；拒绝理由会作为 `HostCallError` 返回给模型 |
| `mode.set {mode: plan\|ask\|auto_edit\|auto\|full_access}` | 按根会话设置 |
| `vars.request` / `bg.list` / `bg.kill {task_id}` | 变量摘要 / 后台任务 |
| `compact.run` / `refine.run` / `refine.apply {id}` | 压缩 / 生成提案 / 按 id 应用提案 |
| `skills.list` / `skills.set_visibility` / `skill.invoke` | 查询 Skill 状态 / 设置会话·项目·用户可见性 / 手动触发 `/skill` turn |
| `mcp.list` / `mcp.set_enabled` / `mcp.reconnect` / `mcp.trust` | 查询 MCP 状态 / 启停与配置写回 / 重连 / 批准或拒绝项目 `.mcp.json` 服务器 |
| `config.get` / `config.set {base_url?, api_key?, model?}` | LLM 配置（原子 patch 保留其余字段，广播给所有客户端） |

**事件（Daemon → TUI）**：`session.attached`（之后紧跟回放）、`session.snapshot`、`user.message`、`llm.reasoning_delta/done`、`llm.text_delta/done`、`llm.usage`、`ptc.exec_start`、`ptc.stdout_delta`、`ptc.exec_end`（含 stdout/stderr 文本）、`ptc.kernel_started`、`approval.request/resolved`、`rlm.tree_update`、`rlm.child_event`、`bg.task_update/done`、`harness.refine_proposal`、`skills.state`、`skill.loaded`、`mcp.state`、`mcp.trust_request`、`mcp.call_start`、`mcp.call_end`、`compact.summary`、`mode.changed`、`daemon.status`、`system.notice`、`error`。

**Attach 语义**：在会话事件锁内完成"订阅 + 回放当前路径上的事件"，客户端恰好收到每个事件一次且按序。之后补发快照、仍待处理的审批、`skills.state`、`mcp.state`、待批准的 `mcp.trust_request`、子 Agent 树和后台任务。审批请求不落盘，因此不会回放出过期弹窗。

**Python RPC**：下行 `exec` / `interrupt` / `inspect_vars` / `shutdown` / `host_result`；上行 `ready` / `stream` / `exec_result` / `vars_snapshot` / `host_call` / `host_cancel`。中断时 daemon 先发 SIGINT，再发带 exec id 的 `interrupt` 帧：内核空闲时 SIGINT 会被忽略，该帧保证排队中的 cell 被跳过、信号丢失时重发。子进程写到 fd 2 的输出每个 cell 最多保留 16KB，作为 `exec_result.subprocess_output` 返回给模型。

---

## 6. 权限模型（`policy/policy.zig`、`sandbox/sandbox.zig`、`agent/reviewer.zig`）

权限由两根轴决定：**沙箱**限定 Python 内核和 shell 命令能碰到什么，**审批**决定越过边界时由谁点头。

| 模式 | 内核 / `sh.run` 沙箱 | 模型写的 Python cell | SDK 写工作区 | SDK 写工作区外 / `.git` | 沙箱外命令（`escalate=True`） |
| :--- | :--- | :--- | :--- | :--- | :--- |
| `plan` | 只读（仅 /tmp 可写） | 直接运行 | **deny** | **deny** | **deny** |
| `ask`（默认） | 工作区可写（`.git` 只读） | 直接运行 | ask（"always" 切到 `auto_edit`） | ask | ask（"always" 按 `(cwd, command)` 放行） |
| `auto_edit` | 同 `ask` | 直接运行 | allow | ask | ask |
| `auto` | 同 `ask` | 直接运行 | allow | **审查模型**批准 | **审查模型**批准 |
| `full_access` | 无 | 直接运行 | allow | allow | allow |

* 沙箱：Linux 用 bubblewrap（`--ro-bind / /`、`--unshare-net`、/tmp 与工作区 `--bind`、`.git` 再 `--ro-bind`；挂载顺序保证后者覆盖前者，工作区在 /tmp 下也成立），macOS 用 `sandbox-exec`（Seatbelt：`deny file-write*` 后放行 /tmp、工作区，再拒绝 `.git`；`deny network*`）。读不受限，网络一律断开。内核的快照目录 `session-artifacts/<id>/` 额外可写。可写根只取自 daemon 的工作区，绝不取自模型传入的 `cwd`；`cwd` 在工作区外的命令按沙箱外处理。
* 启动时探测一次沙箱（`PYLON_SANDBOX=off` 视为不可用）。**沙箱不可用时不静默降级**：`plan`/`ask`/`auto_edit` 下每个模型写的 cell 都要用户批准（"always" 后本会话不再询问），状态栏显示红色"无沙箱"，system prompt 也会如实告知模型。
* 切换模式导致沙箱配置变化时，内核在下一个 cell 前重启：先写快照，再以新配置启动并恢复变量（子会话不做快照，重启后变量清空并如实告知）；没有 dill 时会明确告诉模型变量已丢失。
* `auto` 模式参照 Codex 的 Guardian：沙箱照常开着，审查模型只替用户审越过沙箱的单个动作（`escalate=True` 或 cwd 在工作区外的命令、工作区外或 `.git` 内的 SDK 写入），看到的是宿主解析好的真实路径 / 命令 + cwd / diff。批准只管这一个动作，之后的 cell 仍在沙箱里；若审查过程中模式已切换，放行结果作废。机器上没有沙箱时退回到审整个 cell，cell 内的 SDK 操作不再单独审。
* 审查模型只看到用户自己的消息（跨 `/compact` 保留原始用户约束）和待审动作（不看 assistant 文字和工具输出，防止被说服或被注入）；模型写的 `justification` 会附上，但标明"不是用户的话，不构成授权"。单次待审代码或 diff 超过 16 KiB 时不截断放行，直接降级交由用户审批。返回 `{"decision":"allow"|"block","reason"}`。被拦截时理由作为工具错误返回给模型，并要求它不要用变通手段或间接执行达成同样结果（deny-and-continue）；连续 3 次拦截、或审查调用失败/回复无法解析时，改为询问用户。`auto` 下用户回答的 "always" 不被记住。
* 用户 `!<python>` 直接执行的代码仅对根会话生效（RLM 子会话始终进入模型循环），不经审批但同样运行在当前模式的沙箱里；`!` shell 模式（用户自己的命令）不进沙箱。
* 读：工作区内 allow；沙箱可用或 `auto` / `full_access` 下工作区外读同样 allow（与沙箱边界一致），无沙箱且非 `auto` / `full_access` 时工作区外读 ask。已发现的 Skill 目录树内通过 `fs.read` / `search.*` 的读取放行（仍做 `resolvePath` 防护）。
* **MCP 工具调用（`Effect.mcp`）**：MCP 服务器进程运行在 daemon 沙箱之外；项目级 `.mcp.json` 需先经 `mcp.trust` 用户批准并写入 `mcp_trust`（记录工作区路径 + server 名及原始 `command`/`args`/`url` 指纹）才会启动。每次 `mcp.call` 按工具 `annotations.readOnlyHint` 判定：`plan` 仅放行只读工具（拒绝写操作）；`ask` / `auto_edit` 下只读直接放行，非只读弹窗审批（选择 "always" 后记入会话级 `allowed_mcp_tools`）；`auto` 下非只读走审查模型（使用 `mcp.call` action 并标明服务器描述不构成授权，参数超 16KB 降级询问用户）；`full_access` 全部放行。
* 路径先按词法解析，再对最深的已存在祖先目录做 `realpath`，防止通过 workspace 内的符号链接逃逸或绕过 `.git` 只读保护；越界或通过符号链接进入 `.git` 时，审批弹窗与审查模型均展示解析后的真实目标路径。
* 写文件：审批时展示真实 diff；工作区外或 `.git` 写入不提供“自动允许编辑工作区”选项；`ask` 下工作区写入选 `always` 时显式升级会话模式至 `auto_edit`。审批后若文件已变化则拒绝写入（防止覆盖审批期间的修改）；通过临时文件 + rename 原子写入并保留原权限。`edit.replace` 要求唯一匹配（或传 `replace_all=True`）。
* 沙箱内的 Python 可以直接 `open(..., "w")` 写工作区，不经 diff 审批；`ask` 模式下 system prompt 要求模型用 `edit.*` / `fs.write` 改文件，硬安全边界由沙箱（含 `.git` 只读）保证。
* 子 Agent 共享根会话的 policy 和审批队列，审批弹窗出现在根会话。

---

## 7. 持久化（`~/.pylon/`，目录权限 0700）

* `pylond.sock`（0600）、`pylond.sock.pid`；启动时若 socket 上已有存活的 daemon 则拒绝启动。
* `config.json`（0600）：`base_url` / `api_key` / `model`、`skills`（如 `claude_compat`、`visibility`）、用户级 `mcpServers` 与项目级 `mcp_trust`。
* `sessions/<id>.jsonl`：树形、只追加的会话文件（header + UI 事件、`skill.loaded`、`mcp.call_start/end`、`session_info.skill_visibility`、模型 items、turn、compaction、undo/redo 等 entry），详见 `docs/persistence-design.md`；撤销跨过非只读 MCP 调用时，`rewind` 在通知与 `restore_result.mcp_side_effects` 中明确列出未回滚的调用。
* `sessions/index.json`：根会话索引，可由会话文件重建。
* `session-artifacts/<id>/`：内核快照（`kernel-state.*`、`kernel/<entry>.*`）、`pending.json`、RLM 子会话文件（`rlm/<child>.jsonl`）、后台 shell 输出（`bg-N.log`）、MCP 二进制工具输出（`mcp/<n>.<ext>`）。
* `shadow/<ws_hash>.git`：工作区文件快照。
* `memory.md`：用户级 Memory；Skills 多来源发现按覆盖顺序：`<workspace>/.pylon/skills/` > `<workspace>/.claude/skills/` > `~/.pylon/skills/` > `~/.claude/skills/`；项目 MCP 与可见性覆盖分别保存在 `<workspace>/.mcp.json` 与 `<workspace>/.pylon/settings.json`。

---

## 8. RLM 与后台任务（`rlm/scheduler.zig`）

* 每个子 Agent 是一个子会话（id 形如 `<root>-subXXXX`），运行完整的 agent loop，结果为其最终回答；结束后停止其内核。
* 全局最多 4 个子 Agent 并行，深度上限为 2（根会话和第一层子 Agent 可以再派生子 Agent）。
* `rlm.gather` 阻塞等待全部完成；`rlm.spawn(background=True)` 立即返回，`rlm.wait(id)` 获取结果，完成时发出 `bg.task_done`。
* `bg.kill`：子 Agent → 中断子会话；shell → kill 进程组。

---

## 9. 测试

* `bun run build:zig && bun run test:zig`：Zig 单元测试（diff、policy、glob、store、SSE 收集器、进程组超时等）。
* `bun run test:py`：Python 内核（REPL 回显、SIGINT 中断、host call 取消、变量快照不调用用户 `__repr__` 等）。
* `bun test`：端到端测试，用 `Bun.serve` 模拟 Responses API，覆盖 agent loop、多轮历史、并行调用、中断、审批 / 权限、RLM、会话隔离、内核崩溃恢复、compact、refine、clear、单实例检查、SIGTERM 关机；另有 UI 布局测试。
