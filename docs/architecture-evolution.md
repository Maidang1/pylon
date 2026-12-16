# pylon 架构演进设计

## 当前架构

Zig 的三个可执行文件共用同一套协议和本地 I/O 原语。daemon 持有工作区、会话和任务的生命周期。每个会话按需启动 Python REPL。Python 通过 host call 访问宿主工具，宿主可以根据实际命令、路径和变更内容进行审批。

| 层 | 所有权与入口 |
|---|---|
| [core](../zig/core) | NDJSON 命令与事件、文件与 Git 操作、进程组取消、期限和流式解析。 |
| [engine](../zig/engine) | Session、轮次、模型、内核、MCP、权限和扩展。LLM 与 MCP 适配器在这一层访问网络。 |
| [daemon](../zig/daemon) | 进程锁、信号、Unix socket、连接和订阅。supervisor 把每个客户端连接路由到 worker 进程，每个客户端打开的根会话在自己的 worker 中运行（见 [worker 进程](worker-process-design.md)）。worker 内的 RPC 按连接、会话、轮次、咨询、长任务和扩展分发。 |
| [clients](../zig/clients) | TUI、CLI、ACP 与 Trace。前端解析输入、发送命令、渲染结果。本地离线管理入口由 [CLI 组装入口](../zig/cli_main.zig) 注入实现。 |

### 一次审查如何执行

用户选择工作区、相对基线或单个提交，前端通过共享的 [Review.Request](../zig/core/protocol/review.zig) 发送 target、revision 和 focus。[审查执行器](../zig/engine/agent/review.zig) 在所选工作区内调用 [Git 模块](../zig/core/git.zig) 准备 patch，模型可按需搜索补充证据。Git 子进程接收当次调用的取消令牌。TUI、CLI 和 ACP 的审查入口共用这条执行路径。结果以 `review.result` 保存，后续 attach 可以回放。离线 `diff` 同样使用共享 Git 模块。旧 daemon 没有声明审查能力时，新客户端给出重启指令。

### 会话和日志的写入顺序

| 组件 | 负责的状态 |
|---|---|
| [EventLog](../zig/engine/session/event_log.zig) | journal、序号、流式回放和发布。追加及发布共用日志锁，attach 在同一把锁内安装订阅并取得回放游标。 |
| [ContextWindow](../zig/engine/session/context_window.zig) | 历史、上下文用量、冻结的指令前缀及压缩后的重建。 |
| [ApprovalGate](../zig/engine/session/approval_gate.zig) | 根会话持有审批队列。子会话将审批交给根会话，决定写入会话日志。 |
| [TurnController](../zig/engine/session/turn_controller.zig) | 轮次占用、steering 队列和取消信号。 |

会话日志的 `parent_id` 用于选择对话分支和撤销、重做。调用关系使用事件 payload 中的 `span_id` 和 `parent_span_id`。开始调用时，EventLog 在同一把锁内从会话序列取一个 `u64` 作为 span ID，再取下一个序号写入 `trace.span_start`。结束事件引用开始时的 span ID。新建分支和 JSONL 导出在同一把锁内记录源会话已使用的最大序号。v2 归档的副本从该序号之后继续分配，并保留所选记录里的 span ID 及父子关系。导入 v1 时，保留的 span 引用提供序号下限。恢复旧版副本时，序号会越过已有日志编号及保留的 span 引用。TUI 可以实时显示正在运行的操作，Trace 可以在所选历史分支上重建调用关系。旧日志继续使用已有的 `exec_id` 等字段展示历史。

### 模块与兼容边界

- [协议](../zig/core/protocol/wire.zig) 统一定义命令、事件及其 payload。保留旧版无版本 envelope 的读取能力，连接协商决定新版客户端的发送格式。
- [MCP](../zig/engine/mcp) 将配置与信任、逐个 server 的连接状态、工具目录和调用结果拆开。HTTP transport 在内存中保存凭据及文件版本。刷新按凭据串行，锁内校验磁盘版本，避免多个进程重复消费旋转令牌。收到 401 时最多重放一次。调用方取消或超时会立即结束等待，已在交换的刷新任务可以保存轮换后的凭据。关闭会话和取消通知使用仍然有效的凭据。
- [内核桥](../zig/engine/kernel/bridge.zig) 等待内核完成、退出或截止时间。短时子进程使用 [core/process](../zig/core/process.zig)。持久内核、MCP stdio 和前台交互进程由各自的启动者管理管道、信号和退出。
- [工具 Hook](../zig/engine/extensibility/hooks/tool_use.zig) 中的 `ToolPipeline.run` 处理 Python cell 和 SDK host call 的输入改写、阻断和事后通知。实际路径与 diff 由执行器生成后审批。日志同时保留请求和执行的命令摘要。
- [TUI](../zig/clients/tui) 的 `state/` 处理事件，`components/` 绘制编辑框、状态栏、模态框和会话列表等内容，`renderer/` 负责排版、绘制与 transcript 缓存。[Trace](../zig/clients/trace) 包含离线投影和 HTTP viewer。


## 原始设计记录

以下各节保留 2026-12-12 设计时的路径、初始问题和阶段性决定。第 7 节记录这些决定在后续实现中的去向。

## 0. 范围

本文回答一个问题：在不推翻现有实现的前提下，下一步应该按什么顺序整理 pylon 的模块边界、进程生命周期、事件与协议。每节都分成三部分：

- **现状**：从源码核实的事实；
- **建议**：要做的改动和刻意不做的改动；
- **验收**：改完之后可以观察到的行为。

与其他文档的分工：

- [DESIGN.md](DESIGN.md)：目录结构、进程与线程模型、Agent loop、NDJSON 协议和权限模型的现行说明。本文不重复这些内容。
- [persistence-design.md](persistence-design.md)：会话文件、id/seq/leaf、撤销重做、内核快照、shadow git。本文涉及 journal 的部分以它为准，只补充“调用层级”和“持久/临时事件”的边界。

全文遵守 [AGENTS.md](../AGENTS.md) 的“不要过度防御”：只处理本地单用户真实会遇到的失败（用户中断、命令卡住、服务端不响应、daemon 版本旧），不为高并发或恶意输入设计额外机制。

---

## 1. 架构基线

### 1.1 PTC-first、单 daemon、多前端

- 常规编程轮次的本地工具入口是 `python_repl`（`executeCall`）。每个会话一个常驻 Python 内核，文件、Shell、MCP、子 Agent 都通过 Host SDK 回到 Zig 执行（`tools.dispatch`）。
- 每个用户一个 `pylond`，托管所有工作区的会话、内核和 MCP 连接（`Runtime`）。
- 前端都是独立进程，通过 Unix socket 上的 NDJSON 与 daemon 通信：`pylon-tui`（`zig/tui/`），以及 `pylon-agent` 的 CLI、ACP、RPC 和 Trace viewer（`zig/cli/`）。Trace viewer 每次查询都单独建一条不 attach 的连接（`trace.query`）。

### 1.2 依赖方向

```mermaid
flowchart LR
  TUI["pylon-tui<br/>zig/tui"] --> P["protocol<br/>protocol/ · client.zig"]
  CLI["pylon-agent<br/>zig/cli"] --> P
  TUI --> U["util<br/>tasks · git（计划）"]
  CLI --> U
  D["daemon<br/>daemon/server.zig"] --> P
  D --> E["engine<br/>session · agent · ptc · mcp · llm<br/>hooks · policy · harness · rlm"]
  E --> P
  E --> U
  E -. "NDJSON（每会话）" .-> K[("Python 内核")]
  E -. "JSON-RPC（每工作区）" .-> M[("MCP stdio / HTTP")]
```

规则：

- 前端可以依赖 protocol 和 util，不能依赖 engine 或 daemon；
- daemon 可以依赖 engine；
- engine 不能依赖 tui、cli、daemon，事件只通过 `Runtime.publish` 回调发给 daemon（这一点已经做到）；
- 共享的 Git 和进程模块可以相互复用，依赖方向应避开 UI 与会话业务。

engine 内部的循环引用（session ↔ ptc/bridge、session ↔ agent）不在本次整理范围内。“engine”指不监听 socket、不画 UI 的那一层，它本身会访问网络（LLM、HTTP MCP）。

**现状**中违反规则的地方：

| 位置 | 问题 |
|---|---|
| `loop.zig:1288` | 审查线程 import 了 `../tui/workspace.zig` 的 `reviewEvidence`，engine 依赖 tui |
| `inspect.zig:4` | CLI 依赖 `tui/workspace.zig`，这个文件里放的是 git 逻辑 |
| `cli/commands_args.zig`、`cli/tasks.zig`、`cli/tasks_parser.zig` | 依赖 `tui/prompt_paste.zig` 的 `trim`，是前端之间的小耦合 |
| `manage_mcp.zig:274` | CLI 引用 `mcp/oauth.zig`，只用到了内嵌脚本和 `credentialPath` |
| `mcp/*`、`hooks/`、`session/` | 都引用 `ptc/shell.zig`；`mcp/registry.zig` 还引用 `session/store.zig` 的原子写。这些本质上是 util，只是放错了目录 |

### 1.3 状态所有权

| 状态 | 所有者 | 真相源 | 说明 |
|---|---|---|---|
| 模型上下文、UI 时间线、seq | `Session` | 会话文件 | seq 分配、写 journal、发布在同一把 `event_log.mutex` 下完成（`emit`） |
| 权限模式、审批队列 | 根 `Session`（`policy_storage`、`approvals`） | 内存 | 子 Agent 的审批会汇总到根会话（`requestApproval`） |
| 当前轮次的取消 | `Session.cancel`（LLM）、`Session.shell_cancel`（进程组） | 内存 | `tryBeginPrompt` 重置，`interrupt` 触发 |
| Python 变量、进行中的 host call | `PtcBridge` | 内核进程 + 快照文件 | 每个 host call 有自己的 `CancelToken` |
| 文件快照、MCP 连接与信任、Harness | `Workspace` | shadow git、配置文件 | 同一工作区的会话共享 |
| MCP OAuth 凭据 | 凭据文件（`mcp-oauth/<sha256>.json`） | 磁盘 | daemon 不在内存里保存副本（`authorization`） |
| LLM 配置、后台任务、子 Agent | `Runtime.llm_settings`、`RlmScheduler` | 配置文件、会话文件 | |
| 连接、attach、旁路问答 | `DaemonServer` 的 `ClientConn` | 内存 | |
| TUI 界面状态 | TUI `State` | 由事件推导 | 不是真相源，断开重连后靠回放重建 |

### 1.4 协议渐进类型化

**现状**：

- 信封固定为 `{type, session_id, seq, payload}`（`formatEnvelope`）。
- daemon 用一串字符串比较分发命令（`DaemonServer.dispatch`）。
- TUI 自己维护了一个事件名枚举，遇到不认识的事件名返回 false（`state_timeline.Event`）。
- 前端没有 import `protocol/`。
- 版本能力通过 `workspace.selected` 里的布尔位声明（`server.zig:535`）。

**建议**：

1. 把事件名和命令名集中到 `protocol/` 下的枚举，TUI 和 daemon 共用。会话文件里仍然存字符串，前端遇到不认识的名字时忽略。
2. 只给多个消费者都会读取的 payload 定义结构体：`review.run`、`host.call`、`mcp.call_*`、`approval.*`、`ptc.exec_*`。写入用 `std.json.Stringify`，读取用 `ignore_unknown_fields`。
3. 新增或改变语义的命令都加一个能力位。daemon 版本旧时，前端提示 `daemon restart`，参照 `trace.zig:66` 的做法。

**不做**：给全部命令和事件定义 tagged union、带版本号的 schema。

---

## 2. 贯穿示例：`/review`

### 2.1 现状

1. 客户端解析参数并在本地生成 patch：TUI 走 `runDiff`，CLI 走 `inspect.run`，两者都调用 `Review.patch`。
2. 客户端发送 `review.run {text: focus + patch, revision: evidence_rev}`（`client_host.zig:49`、`inspect.zig:116`）。patch 最大 2 MiB，夹在一个文本字段里传过 socket。
3. daemon 执行 `tryBegin` 后启动 `reviewThread`。模型最多走 12 步，`review_search` 调用会转到 `reviewEvidence`，在 `s.workspace.path` 下执行 `git grep`。
4. 结果以临时的 `consult.answer` 广播出去（`loop.zig:1279`），CLI 最多等待 600 秒。

存在的问题：

- patch 在客户端的目录里生成，取证在会话工作区里做，两个阶段各自选择目录；正常连接时可以一致，但 RPC 请求本身没有将两次操作绑定到同一工作区。
- `git` 没有期限和取消令牌，也不放进独立进程组，并且会一直读到 EOF。如果用户在 `git grep` 运行时中断，要等 git 自己结束。
- engine 反向依赖 tui。
- 审查结果没有离线历史。

### 2.2 建议

- **git 逻辑下沉**：把 `Review`、`diff`、`reviewEvidence` 和 `BoundedText` 移到 `zig/util/git.zig`，抽出并复用现有 `shell.run` 的短命进程执行能力，保留 Git 的退出码约定、未跟踪文件流式计数和原有截断提示，带进程组、`timeout_ms`、`max_output` 和 `token`。`publishGist` 只有 TUI 用，继续留在 TUI。
- **客户端只发选择**：`review.run {target: "uncommitted" | "base" | "commit", revision?, focus?}`。客户端用同一个 `Review.parse` 在本地检查语法，语法错误不需要连 daemon 就能报出。
- **daemon 在会话工作区生成 patch**：`reviewThread` 在 `s.workspace.path` 下调用 `Review.patch`，令牌使用 `&s.shell_cancel`（中断时会被触发）。patch 为空时直接回复“没有改动”并结束轮次。
- **固定适用的 revision**：`base` 固定为生成 patch 时的 `HEAD`，`commit` 固定为该提交；`uncommitted` 没有 revision 可以固定，取证读的是当前工作树，并在审查指令里写明这一点。
- **diff 独立且离线可用**：`/diff` 和 `pylon-agent diff` 继续在客户端调用 `util/git.zig`，不需要连接 daemon（保持 `inspect.zig:67-73` 现有行为）。
- **兼容性**：`workspace.selected` 增加 `review_target` 能力位；daemon 版本旧时前端提示重启，不长期保留旧的 `text` 路径。
- 结果事件这一期仍然沿用 `consult.answer`，是否落盘放到第 4 期决定。

### 2.3 验收

- 在 `zig/{agent,session,ptc,mcp,llm,daemon,harness,hooks,rlm,util}` 中搜索 `../tui/` 和 `../cli/`，没有结果。
- daemon 停止时，`pylon-agent diff` 仍然输出暂存区、工作区和未跟踪文件三段（迁移 `client_host.zig:122` 和 `inspect.zig:141` 的现有测试）。
- `pylon-agent review --base main`：socket 上只传 target/revision/focus，不再传 patch。审查结果中的 findings 与 `--commit`、`--uncommitted` 三种模式各自正确。
- E2E：分别让生成 patch 的 git 和 `review_search` 的 git 等待，再中断当前审查。期望轮次在约 1 秒内结束，`daemon.status` 回到 idle，进程组已经消失。
- 连接旧 daemon 时，`/review` 显示重启提示，而不是 `MissingText`。

---

## 3. 进程生命周期、取消与期限

### 3.1 现状

| 类别 | 例子 | 期限与取消 |
|---|---|---|
| 短命进程，已统一 | `sh.run`、`search.rg`、hooks（`hooks.zig:792`）、shadow git（`shadow_git.zig:263`）、quality gate | 走 `shell.run`：独立进程组、期限、`CancelToken`、输出上限 |
| 短命进程，未统一 | 审查用的 git（见 §2）、OAuth 刷新（`oauth.zig:23`） | 未接入调用方的期限与取消；Python 刷新请求本身设置了 20 秒 socket 超时 |
| 短命进程，自带期限 | 模型列表 `curl --max-time 10`（`models.zig:33`） | 可以接受 |
| 持久：Python 内核 | 每会话一个（`bridge.zig:139`） | 独立进程组；惰性启动，崩溃后重启并从快照 revive。exec 用条件变量等待（`waitPending`）；快照请求仍是 20ms 轮询（`waitPendingFor`） |
| 持久：MCP stdio | 每工作区每个服务器一个（`stdio.zig:73`） | 独立进程组；关闭时依次关 stdin、发 TERM、发 KILL，每步等 2 秒（`closeAndDestroy`） |
| 持久：MCP HTTP | 不启动进程，靠 `Mcp-Session-Id` 维持逻辑会话 | 每次 POST 新建一个 `std.http.Client`，`keep_alive=false`，由 `WatchCtx` 负责期限和取消（`post`） |
| 后台任务 | `sh.bg`（`scheduler.zig:618`） | 独立进程组，输出写日志文件 |

**OAuth 的实际路径**：

- **快路径**：配置了 OAuth 凭据路径的 POST 调用 `authorization` 读凭据文件。凭据无到期时间，或距离到期超过 30 秒，就直接返回 `Bearer`，不启动子进程。
- **慢路径**：临近过期时，以 `python3 -I` 运行内嵌的 `oauth.py` `token` 子命令。脚本先在凭据目录上加 `flock`（`grant_lock`），然后在锁内重新读取文件、重新判断是否过期，必要时才刷新（`oauth.py:199-207`）。

因此，daemon 内并发的 POST，以及 daemon 与 `mcp login` 之间，同一时刻最多只有一个刷新在进行，其余请求等锁之后直接读到新 token。

单个 HTTP 请求在 Python 侧有 20 秒超时（`oauth.py:40`），但 Zig 侧调用时没有期限，也没有传入 `post` 手上已有的 `cancel_token`。

**MCP HTTP 关闭会话时的 DELETE**（`closeSession`，由 `destroyTransport` 在重连、重载和关机时调用）有三个问题：

- `request(.DELETE)` 之后直接调用 `receiveHead`（`http.zig:373`），没有 `sendBodiless()`，请求头实际没有发出去；
- 只带配置里的静态 `Authorization`（`http.zig:357`），不走 OAuth，使用 OAuth 的服务器收不到凭据；
- 没有 `WatchCtx` 期限，关机路径可能等在对端身上。

### 3.2 建议（优先级从高到低）

1. **审查用的 git**：改走 `shell.run`，见 §2。
2. **OAuth 刷新**：改为 `shell.run`，将调用方的剩余期限传给刷新进程，刷新和随后的 HTTP 请求共用同一截止时间，`token` 用 `post` 收到的 `cancel_token`。超时或取消时，如实报告“OAuth 刷新超时/已取消”，不要回退到旧 token 假装成功。
3. **DELETE**：补上 `sendBodiless()`；与 `post` 共用同一段请求头构造（静态头 + OAuth 快路径）；用 `WatchCtx` 设一个短期限（约 2 秒）。如果 token 已经过期就跳过这次 DELETE，关机时不为它启动刷新进程。DELETE 本来就是 best-effort。
4. **不做**：在 HttpTransport 里缓存 token、加进程内刷新锁（`flock` 加锁内复查已经足够，读一个小文件的开销可以忽略）；把内核的等待改成条件变量（只剩快照请求和关机两处轮询，实际影响很小）。

### 3.3 验收

- 从审查取证与 OAuth 刷新两个入口验证子进程会响应调用方取消；中断审查后仍可开始下一轮。
- 用一个会挂住的本地 token 端点测试：凭据已过期时调用 MCP 工具，然后中断轮次。期望及时返回并提示刷新已取消。另外设置较短的 MCP 调用期限，验证超时后返回明确的超时错误。可以扩展现有的 `tests/mcp_oauth.test.ts`。
- 用本地 HTTP MCP fixture 测试：`mcp.reconnect` 或 daemon 停止时，fixture 收到带 `Mcp-Session-Id` 和 `Bearer` 的 DELETE。fixture 不响应时，daemon 停止的耗时不超过 DELETE 期限加上原有的关机时间。

---

## 4. Hook、审批与 trace

### 4.1 现状

- `python_repl`（`executeCall`）和 host call（`tools.dispatch`）各有一份几乎相同的 PreToolUse/PostToolUse 代码。
- 两者的差异：别名（cell 没有别名，host call 用 `toolAliases`）、取消令牌（`shell_cancel` 与每个调用自己的 token）、被 hook 拦下后的记录方式（cell 写 `tool.skipped`，host call 返回错误结果）。
- 审批不在 hook 外层统一做，而是在各个 executor 里按具体副作用构造 `ApprovalRequest`：path、diff、cwd、escalate、MCP 只读属性等（`Ctx.gate`）。其中 diff 等信息要执行到一半才算得出来。cell 的审批是 `.cell`（`loop.zig:936`）。
- trace 中，cell 的原始代码在 `function_call` item 里，实际执行的代码在 `ptc.exec_start` 里，两者可以对照。host call 只记录模型给的原始参数（`recordHostCall`，调用处在 `bridge.zig:1046`），看不出 PreToolUse 是否改写了参数。`mcp.call_start/end` 不带 `exec_id`（`tools.zig:949-987`），无法归到所属的 cell 下。

### 4.2 建议

- 抽出一个共用的 `runToolHooks(pre/post)` 包装函数，把上面三处差异作为参数传入。它只负责 hook，不负责审批。
- 审批继续留在 executor 内部按副作用检查，不引入统一的 Approval 阶段。
- `tools.dispatch` 把实际执行的参数交给 `recordHostCall`。参数被改写时，`host.call` 的 `summary` 取实际执行的参数，并额外记录 `requested_summary`；没有改写时 payload 保持原样。
- `mcp.call_start/end` 加上 `exec_id`，取值与 `host.call` 相同（来自 `PtcBridge.current_exec`）。

### 4.3 验收

- 配置一个 PreToolUse hook，把 `sh.run` 的命令改写掉：trace 同时显示请求的命令和执行的命令。不配 hook 时，事件 payload 与现在逐字节一致。
- 在 cell 里调用 MCP 工具：Trace viewer 把它显示在该 cell 下面（`trace_history.zig:156` 已经按 `exec_id` 分组）。
- 现有的 hook 测试（block、updated_input、additional_context）对两条路径都通过。

---

## 5. Journal、事件持久性与回放

### 5.1 `parent_id` 和调用父子关系分开

`parent_id` 表示对话路径：常规追加挂到当前 leaf，分支操作也可显式指定父节点（`writeEntryLocked`，[persistence-design §5.3](persistence-design.md)）。`rebuildContext`、撤销重做和回放时的路径集合（`beginReplayLocked`）都依赖它。

调用层级一律放在 payload 里：

- cell 用 `exec_id`；
- host call 和 MCP 调用通过 `exec_id` 归属到 cell，MCP 调用另有自己的 `id`；
- 子 Agent 有独立的会话文件，进度通过 `rlm.child_event` 转发。

不要把调用父子关系写进 `parent_id`，也不新建 span 树，继续复用 `exec_id` 即可。

### 5.2 持久与临时的划分

规则：

- **落盘**：离线历史需要的内容，包括完成事件、结果、决策；
- **不落盘**：增量帧（`*_delta`）、状态（`daemon.status`）、等待回答的提示（`approval.request`、`mcp.trust_request`），以及只发给某个连接的回复（`seq: 0`）。

客户端 attach 时会补发仍在等待的审批（`forEachPendingApproval`），TUI 按 `call_id` 去重（`state_panels.zig:203`），所以重连的客户端能看到并处理待审批项。真正缺的是**已经结束的审批没有离线历史**：`approval.request` 和 `approval.resolved` 都不落盘（`session.zig:1492`、`emitResolved`）。

目前只能间接看到一部分结果：

- auto 模式下 reviewer 的拦截会作为 `system.notice` 落盘（`reviewAction`）；
- 用户拒绝的操作会表现为 `tool.skipped` 或 `host.call` 的错误；
- 执行本身可能留有记录，但离线历史缺少一条直接说明谁批准了这次操作的决策记录。

**建议**：

- `approval.resolved` 改为落盘，并补充 `kind`、截断后的 `command`、`decision`、`source`（`user` / `cancelled`）字段；reviewer 放行时追加一条同类记录。
- `approval.request` 继续不落盘，这样回放时不会弹出已经过期的审批框。
- `emitResolved` 当前在持有 `r.mutex` 时发布。落盘后，这把锁下会多一次本地追加写。现有的锁顺序 `mutex → event_log.mutex` 保持不变，本地单用户场景可以接受。
- 审查结果可以考虑改用独立的落盘事件 `review.result`。`consult.answer` 继续专用于旁路问答，TUI 已经按 `seq` 区分私有和公开回答（`state_timeline.zig:161`）。

### 5.3 回放与订阅的交界（拆分 Session 时必须保留的不变量）

- `attach` 在 `event_log.mutex` 内完成两件事：订阅，以及取当前路径集合并安排回放（`enqueueReplay`）。之后的实时帧排在回放任务后面，不重复也不丢失。
- attach 之前已经发出的临时帧无法补回，由落盘的 `*_done` 事件兜底。
- 释放锁之后补发的快照、待审批项、信任请求和子 Agent 树都是回复帧，客户端需要能幂等处理。
- 任何形式的 EventLog 拆分，都必须让“分配 seq、写 journal、发布”留在同一把锁下（`emit`）。

### 5.4 验收

- daemon 重启后，Trace 能显示“`sh.run …` 由用户批准”和“…由用户拒绝”。
- 在审批等待中 attach，只出现一个审批框；回放包含 `approval.resolved` 的旧审批时，不会弹框也不会报错。
- 不带新字段的旧会话文件仍能正常回放（`cli/trace_history_fixtures.json` 继续通过）。

---

## 6. 分期

| 期 | 内容 | 可观察的验收 |
|---|---|---|
| 1 | `util/git.zig`；`/review` 改为发送 target/revision/focus，由 daemon 生成 patch 并可取消取证；diff 保持离线可用 | §2.3 |
| 2 | OAuth 刷新加期限和取消；DELETE 补上发送、凭据和期限 | §3.3 |
| 3 | 共用 hook 包装；trace 区分原始参数与执行参数；`mcp.call_*` 带 `exec_id` | §4.3 |
| 4 | 审批决策落盘；可选的 `review.result`；`protocol/` 事件名枚举 | §5.4、§1.4 |

每一期都应能独立合入，并通过 `bun run build:zig`、`bun run test:zig`、`bun run test:py`、`bun test`、`bun run typecheck`。

### 实现后的回放行为

- `review.result` 和 `approval.resolved` 都写入会话日志。重做从当前 leaf 向上查找时会跳过这两类事件和 token 用量记录。生成空审查结果、返回 findings 或收到后台审批决定后，原来的重做目标和快照仍可使用。
- `host.call` 用 `input_rewritten` 标出 Hook 提供了新参数。Trace 展示有变化的命令摘要，MCP 事件会同时保留请求摘要和实际参数摘要。写入和编辑类的审批决定带上目标路径。
- OAuth 刷新出错时会说明中断或超时发生在刷新阶段。关闭会话、取消通知和服务端请求的短时回复只使用仍然有效的凭据。

## 7. 原推迟项的实现位置

| 原推迟项 | 实现 |
|---|---|
| Session 职责拆分、内部依赖方向 | 四个状态组件以及 Session 使用的内核接口见 [session](../zig/engine/session)。[组装入口](../zig/engine/composition.zig) 为 Runtime 注入内核、审批 reviewer、轮次结束动作和 RLM 调度器。 |
| McpRegistry 拆分 | [registry](../zig/engine/mcp/registry.zig) 管理连接和生命周期。[config](../zig/engine/mcp/config.zig)、[catalog](../zig/engine/mcp/catalog.zig)、[server_entry](../zig/engine/mcp/server_entry.zig)、[result](../zig/engine/mcp/result.zig) 各自管理配置、目录、单服状态和调用结果。 |
| 版本化命令与事件 | [commands](../zig/core/protocol/commands.zig)、[events](../zig/core/protocol/events.zig) 定义带标签的联合类型。[wire](../zig/core/protocol/wire.zig) 处理线上格式和版本兼容。 |
| OAuth 401 重放、缓存和刷新互斥 | [http](../zig/engine/mcp/http.zig)、[oauth](../zig/engine/mcp/oauth.zig) 和 [跨进程凭据锁](../zig/core/oauth.py)。 |
| 内核的超时等待 | [PtcBridge](../zig/engine/kernel/bridge.zig) 按事件、内核代次和绝对截止时间等待。 |
| 共享 I/O 与文本原语 | [process](../zig/core/process.zig)、[fs](../zig/core/fs.zig)、[sse](../zig/core/sse.zig)、[text](../zig/core/text.zig)。 |
| 持久调用树 | [span 生产与完成](../zig/engine/session/spans.zig)、[实时状态](../zig/clients/tui/state/span_activity.zig)、[分支投影](../zig/clients/trace/trace_spans.zig)。 |
| 共用工具执行流程 | [ToolPipeline](../zig/engine/extensibility/hooks/tool_use.zig) 处理 Hook，模型 cell 和宿主工具通过各自的执行器提供审批、执行和 trace。 |
| 四层目录及终端拆分 | [Zig 模块索引](../zig/README.md)、[renderer](../zig/clients/tui/renderer)、[components](../zig/clients/tui/components)、[依赖方向测试](../tests/architecture.test.ts)。 |

## 8. 验证

四层目录迁移和 `ToolPipeline` 合并后的工作树通过原生构建、Zig 测试（24/24 个构建步骤）、30 个 Python 测试、196 个 Bun 测试（30 个文件）及 TypeScript 类型检查。四期实现也在独立检出中通过这五项检查。各期的 Bun 全套均经过重跑，最终通过数依次为 176、176、176、178。

| 场景 | 验证入口 |
|---|---|
| 模块依赖方向，以及 Session、Runtime 的传递依赖 | [架构测试](../tests/architecture.test.ts) |
| 新 CLI 和原生 TUI 连接历史 daemon 的重启提示，以及无 Hook 时的 `host.call` 字节兼容性 | [历史 daemon 对照测试](../tests/historical-daemon.test.ts) |
| 同一凭据收到并发 401、刷新期间按 Esc、刷新超时或停服 | [OAuth 刷新测试](../tests/mcp_oauth_retry.test.ts) |
| HTTP 会话过期后重连、调用期间 reload / 停服、stdio 崩溃后恢复 | [MCP 生命周期测试](../tests/mcp_lifecycle.test.ts) |
| Python 后台任务所属的 cell、跨 fork / import / restart 的调用关系，以及撤销后才完成的调用 | [调用链回放测试](../tests/trace_spans.test.ts) |

端到端测试的 socket 驱动连接显式传入的测试 socket。验证旧 daemon 的自动重启时，测试会显式启用自动启动并指定临时 home。历史兼容测试从 Git 对象构建固定版本的 daemon，浅克隆缺少该提交时，测试会给出获取该提交的命令。
