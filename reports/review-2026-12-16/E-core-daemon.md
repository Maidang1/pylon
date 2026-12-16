# E：core / daemon 只读评审

## 概述

- 范围：`zig/core/`、`zig/daemon/`，共 67 个文件、8,269 行；重点检查 socket 生命周期、线程跟踪、replay/live 排序、RPC 分发、协议编解码与共享 I/O。
- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。开始时 `git status --short` 为空。
- 结论：**P0 0 条，P1 3 条，P2 1 条，P3 1 条**。未把未证实的并发风险或极端资源耗尽情形计入缺陷。
- 验证：用仓库现有 `withSessionDaemon` fixture 和原生 `pylond` 对 E-01 做了实测；其他发现注明为代码路径证明。全量构建、单测与 E2E 由主评审统一执行，本报告不重复认领这些结果。
- 未修改源码、配置常量或提交代码；只写本报告。假设两个本地客户端同时连接同一会话属于正常用法（TUI、RPC、后台调度本来就可共存），不假设不可信远程客户端或高并发生产负载。

## P0

暂无已确认项。Git hook 的只读保证失效按 P1 记录，未夸大为已发生数据损坏。

## P1

### E-01：带 launch options 的“实施计划”在 attach 失败后仍启动新会话任务

- **严重度：P1；置信度：10/10；已实测复现。**
- 位置：`zig/daemon/dispatch_turns.zig:51-56`；`zig/daemon/server.zig:675-677`。
- 调用链：
  1. `plan.implement` 创建新的目标会话，然后先执行 `target.tryBeginPrompt(true)`。
  2. 之后 `self.attach(conn, target)` 调用 `s.applyLaunch(conn.launch)`。
  3. `Session.applyLaunch` 遇到 busy 会话且 options 非空必定返回 `SessionBusy`：`zig/engine/session/session.zig:288-293`。
  4. `attach` 把失败转成 error 帧后直接返回 void，调用方无法区分失败；紧接着仍 spawn `runTurnThread`，并返回新会话的 `turn.accepted`。
- 触发方式：使用 `--model` / `--provider` 等 invocation options，或者在当前连接执行 `config.set` `{session_only:true,...}` 后，进入 plan 模式并实施计划。后者会保存 `conn.launch`，证据为 `zig/daemon/dispatch_connection.zig:68-73`。
- 实测步骤：通过 `withSessionDaemon` 创建 `planning` → `config.set {session_only:true,model:"launch-model"}` → `mode.set {mode:"plan"}` → `plan.implement {plan:"Do nothing; report ready"}`。
- 捕获结果：
  ```text
  error: Cannot apply launch options: SessionBusy
  turn.accepted: session_id=sess-1a27de1661f
  session.inspect: session_id=planning, model=launch-model
  ```
  没有收到目标会话的 `session.attached`。本次短探测未等到模型请求，实测结论限于“错误后仍接受新 turn、连接留在旧会话”；调用代码明确已 spawn 新 worker。
- 影响：用户收到失败后，任务仍被接受到未订阅的新会话；目标也没有继承 invocation provider/key/resources。UI 留在原 plan 会话，用户看不到新任务后续状态，重复操作可能再创建一份任务。
- 建议：让 `attach` 返回可传播错误；对新会话先成功应用 launch options / 完成附着，再占用 turn slot 并启动，失败时不得继续确认接受任务。
- 测试缺口：`tests/codex_workflows.test.ts:9-29` 只测没有 launch options 的计划流程。增加非空 invocation options，断言附着 session、实际模型/资源和 accepted session 一致，并断言失败时没有后台 worker。

### E-02：session.close 未占用生命周期独占状态，会与新 turn 竞争并停掉其内核

- **严重度：P1；置信度：9/10；代码路径证明，未做调度时序实测。**
- 位置：`zig/daemon/worker_close.zig:39-66`，尤其 `42`、`60-65`。
- 关闭流程只在开头检查 `root.isBusy()`，随后 kill 子任务、退休长期任务、逐会话等待 `isBusy()==false`，然后 `clearAcpServers()` / `kernel.stop()`。整个过程没有 `tryBegin()`，也没有 closing 状态。
- 相比之下，另一连接的 `prompt.submit` 会在 `zig/daemon/dispatch_turns.zig:155-164,190` 占用 busy 并启动；`TurnController.tryBeginPrompt` 只检查 busy，不检查 close：`zig/engine/session/turn_controller.zig:49-58`。
- 最小合法时序：
  ```text
  close 连接：while (s.isBusy()) 检查得到 false
  prompt 连接：tryBeginPrompt -> busy=true -> spawn 执行线程
  close 连接：clearAcpServers -> kernel.stop -> session.closed
  ```
  `clearAcpServers` 短暂持有 session mutex，但不重检 busy，也不跨越 `kernel.stop`：`zig/engine/session/session.zig:247-252`。
- 影响：关闭会在新 turn 执行期间停止其内核，或在关闭回复后让已启动的 turn 再起内核；“session.closed”不保证该会话树已经停止。等待子会话结束期间同样可能被本地调度重新启动。
- 建议：在 session/turn 生命周期层原子取得关闭所有权，阻止该树的新 turn / 任务准入，再等待现有任务退出并停内核；操作失败也要明确恢复或保留 closing 状态。不要仅在 stop 前再加一次无锁观察。
- 测试缺口：目前检索到的 TS 测试中没有原生 `session.close` 双连接交错测试。增加可控 barrier：close 完成 idle 判断后并发 submit，要求 submit 被拒绝，或 close 等待新工作按契约退出，不能中途停其内核。

### E-05：只读 review 的裸 Git 调用仍执行 core.fsmonitor 命令

- **严重度：P1；置信度：9/10；Git hook 执行由 A 评审实测，plan 入口为代码路径证明。**
- 位置：`zig/core/git.zig:54-78,140-158`；调用入口：`zig/engine/agent/review.zig:37`。
- Git wrapper 仅加 `-c color.ui=false`，直接执行 `process.run`。`--no-ext-diff --no-textconv` 阻止外部 diff/textconv，但没有阻止读取索引时执行 `core.fsmonitor` 配置中的命令；该 wrapper 也未经过 session sandbox/policy。
- A 评审提供的无文件写入探针：
  ```sh
  git --no-optional-locks -c core.fsmonitor='printf "PYLON_REVIEW_READONLY_HOOK_PROBE\n" >&2; false' diff --no-ext-diff --no-textconv --relative --quiet -- .
  ```
  stderr 出现 marker，证明“读 diff”确实可执行 fsmonitor 命令。该实测没有运行完整 plan 会话，也没有写入越界文件；plan 模式仍走同一 wrapper 是 `dispatch_consult.zig:37-47` → `review.zig:37` 的静态调用链结论。
- 影响：执行只读 review 时，仓库 Git 配置中的 fsmonitor 脚本以宿主进程权限运行，不受该会话 plan/read-only 限制。它可能产生用户并未授权的副作用。
- 建议：在这条只读 Git 查询路径显式设置 `core.fsmonitor=false`，并对确实需要执行外部 helper 的路径按既有 sandbox/policy 处理。`zig/engine/agent/autonomous_snapshot.zig:8` 已有禁用 fsmonitor 的先例，无须新建通用防御框架。
- 测试：用临时工作区中的 marker hook 测试 plan review 不执行 hook，正常 diff 仍可读取。

## P2

### E-03：统一 diff 丢失末尾换行信息，审批看不到真实字节改动

- **严重度：P2；置信度：10/10；代码路径证明。**
- 位置：`zig/core/diff.zig:11-15,28-38,51-54`。
- `splitLines` 删掉终止换行产生的空段，却不保存“是否有末尾换行”。因此 `old="a"` 与 `new="a\n"` 得到相同的行数组，`unifiedDiff` 在第 38 行只返回文件头，无 hunk。其他涉及文件末行的改动也不会产生标准的 `\ No newline at end of file` 标记。
- 影响：这不只是输出美观问题。`zig/engine/kernel/tools.zig:447-457,465` 和 `504-517` 把该 diff 交给写入审批，随后仍按完整字节写入文件；用户看见“没有内容变化”的预览，文件却被实际改动。精化文件提案也复用此函数。
- 建议：拆行时保留末尾换行状态，把 EOF-only 变化作为真实 hunk，并对没有换行的末行输出标准标记。
- 测试缺口：`zig/core/diff.zig:58-75` 只覆盖两侧都有末尾换行和新建文件。增加有→无、无→有和末行内容改变三个直接用例即可，不需要大规模 fuzz 或新抽象。

## P3

### E-04：顶层 README 的持久化锁和启动符号已过期

- **严重度：P3；置信度：10/10；文档与当前源码比对。**
- 位置：`README.md:25,27`。
- 文档把 home lock 指向 `zig/main.zig:lockHome`，实际函数位于 `zig/daemon/main.zig:47`。文档称 seq/journal/replay 由 `Session.file_mutex` 串行化，实际实现为 `EventLog.mutex`：`zig/engine/session/event_log.zig:19-24,259-262`，daemon attach 也使用 `s.event_log.mutex`：`zig/daemon/server.zig:692-702`。
- 影响：读者按文档找锁和修改并发代码时会追到不存在的字段/符号；当前实际锁顺序并不是此项发现的缺陷。
- 建议：更新为当前模块与符号；不必为 README 增加运行时兼容层。

## 待确认

1. **停机与新工作区初始化的交错。** `zig/daemon/main.zig:169-172` 关闭 socket 后立即开始 Runtime 清理，并未先等 dispatch reader 退出；`zig/engine/runtime.zig:175` 无 `workspace_mutex` 遍历 workspaces，而已经在执行的 `workspace.select` 可经 `Runtime.workspace` 在 `208-240` append/realloc。尚未构造可控交错；需要 engine 评审确认上层是否已有退出排他机制。

## 已检查清单

### 完整读取的本区域文件

- `zig/core/README.md`
- `zig/core/bedrock_endpoint.zig`
- `zig/core/custom_message.zig`
- `zig/core/diff.zig`
- `zig/core/factory_prompt.zig`
- `zig/core/fs.zig`
- `zig/core/git.zig`
- `zig/core/http_endpoint.zig`
- `zig/core/image_url.zig`
- `zig/core/model_prices.zig`
- `zig/core/oauth.py`
- `zig/core/oauth_helper.zig`
- `zig/core/path_glob.zig`
- `zig/core/process.zig`
- `zig/core/project_memory.zig`
- `zig/core/protocol/README.md`
- `zig/core/protocol/approval.zig`
- `zig/core/protocol/autonomous.zig`
- `zig/core/protocol/board.zig`
- `zig/core/protocol/commands.zig`
- `zig/core/protocol/events.zig`
- `zig/core/protocol/frames.zig`
- `zig/core/protocol/hook_inspection.zig`
- `zig/core/protocol/launch.zig`
- `zig/core/protocol/management.zig`
- `zig/core/protocol/pending.zig`
- `zig/core/protocol/reporting.zig`
- `zig/core/protocol/review.zig`
- `zig/core/protocol/semantic.zig`
- `zig/core/protocol/spans.zig`
- `zig/core/protocol/tool_events.zig`
- `zig/core/protocol/tool_schema.zig`
- `zig/core/protocol/trace_entry.zig`
- `zig/core/protocol/transport.zig`
- `zig/core/protocol/usage.zig`
- `zig/core/protocol/wire.zig`
- `zig/core/provider_auth.zig`
- `zig/core/provider_oauth.py`
- `zig/core/provider_transport.zig`
- `zig/core/reporting/settings.zig`
- `zig/core/reporting/trace.zig`
- `zig/core/reporting/transport.zig`
- `zig/core/resource_settings.zig`
- `zig/core/sse.zig`
- `zig/core/tasks.zig`
- `zig/core/text.zig`
- `zig/core/values.zig`
- `zig/core/workspace_files.zig`
- `zig/core/worktree.zig`
- `zig/daemon/README.md`
- `zig/daemon/branch_summary.zig`
- `zig/daemon/dispatch_connection.zig`
- `zig/daemon/dispatch_connections.zig`
- `zig/daemon/dispatch_consult.zig`
- `zig/daemon/dispatch_custom.zig`
- `zig/daemon/dispatch_deletion.zig`
- `zig/daemon/dispatch_delivery.zig`
- `zig/daemon/dispatch_edges.zig`
- `zig/daemon/dispatch_extensions.zig`
- `zig/daemon/dispatch_long_tasks.zig`
- `zig/daemon/dispatch_reporting.zig`
- `zig/daemon/dispatch_sessions.zig`
- `zig/daemon/dispatch_transport.zig`
- `zig/daemon/dispatch_turns.zig`
- `zig/daemon/main.zig`
- `zig/daemon/server.zig`
- `zig/daemon/worker_close.zig`

### 说明文档、调用链和测试

- 完整读取：`AGENTS.md`、`README.md`、`zig/README.md`。
- 完整读取调用链：`zig/engine/session/image_replay.zig`、`zig/engine/session/event_log.zig`、`zig/engine/agent/consult.zig`、`zig/engine/session/turn_controller.zig`、`zig/engine/session/kernel.zig`、`zig/engine/agent/review.zig`、`zig/engine/agent/rlm/delivery.zig`、`zig/clients/rpc/delivery.zig`、`zig/clients/shared/factory.zig`。
- 定点读取（非全文件覆盖）：`zig/engine/session/session.zig` 的 launch、archive、busy、destroy/ACP 路径；`zig/engine/session/manager.zig` 的 session 所有权、查找与停机快照；`zig/engine/runtime.zig` 的 deinit/workspace；`zig/engine/kernel/bridge.zig` 的 stop；`zig/engine/kernel/tools.zig` 的写入审批；`zig/clients/shared/client.zig` 的 workspace 选择。
- 完整读取测试：`tests/codex_workflows.test.ts`、`tests/delivery_worker.test.ts`、`tests/fixtures/session-daemon.ts`。其他测试只按关键词检索，不声称完整评审。

### 检查后未判定为缺陷的关键路径

- `TaskGroup.spawn` 的 active 计数、spawn 失败回退、close→wait 顺序。
- client reader 等待 writer/branch worker 退出，consult.deinit 等待 private workers，再关闭 stream 和释放连接。
- replay job 所有权、pending replay 替换、queued_before 分界；attach 和 live publish 共享 event_log 锁，避免捕获边界与订阅安装之间漏帧。
- 64 MiB live queue 上限；writer 所有的 batch 与当前排队区有独立生命周期，不误称这是单连接总 RSS 上限。
- socket 启动保留普通文件/符号链接，只删除 ConnectionRefused 的旧 socket；owns_socket 控制退出清理。
- wire 版本拒绝、未知 command 报错、未知 event 可跳过、直接回复 seq=0；`sender:null` 的默认值处理已核实，不是缺陷。
- 多数 core 函数明确借用短期 arena；未把 arena 内的临时分配误报为常驻 allocator 泄漏。
