# A：Agent loop、压缩与递归调度评审

## 概述

- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。
- 范围：`zig/engine/agent/` 全部文件，重点检查 turn 生命周期、取消、子代理调度、压缩、Factory 和自主验收。
- 结论：**P0 0 项，P1 8 项，P2 1 项，P3 0 项**。另有 1 项跨区域待确认。
- 方法：逐文件静态审阅，检查直接调用方及所有权；RLM、长期任务/Factory、reviewer/验收三组独立审阅后交叉确认。
- 验证范围：仅 A-03 的 Git hook 行为做了无文件写入探针；其余发现是明确的代码数据流或可行线程交错，**未声称 E2E 实测复现**。全量构建与测试由总评审员统一执行，本报告不重复运行。
- 只写本报告。未修改源码、常量、配置，未 commit。调度死锁示例假设用户允许至少两层递归；图片路由示例假设已配置文本模型和 `imageModel`。

## P0

未确认 P0。不把存在安全边界错误直接等同于已成功利用，也不把取消竞态直接称为已发生数据损坏。

## P1

### A-01：同一父代理并发等待会过早恢复执行槽，可能使递归任务树死锁

- **位置**：`zig/engine/agent/rlm/scheduler.zig:1408-1426`；调用点 `:1432-1447`、`:1095-1104`。
- **置信度**：高；静态可行线程交错。
- `yieldSlotLocked` 即使发现父任务的槽已经被另一个等待释放，仍返回同一个父 Task。每个 `wait` / `collect` 随后各自 `defer resumeSlotLocked`，没有记录同一父任务还有多少等待未完成。
- 可行时序：根启动 P1～P4；每个 Pi 启动 Ai、Bi，两者声明相同 `owned_paths`，然后 `asyncio.gather(rlm.wait(Ai), rlm.wait(Bi))`。两个 wait 都进入后，父槽释放；Ai 运行，Bi 被同级 scope 阻塞。
- Ai 完成释放槽后，其 `wait(Ai)` 可先于 Bi 的启动线程拿到 scheduler 锁，并抢回 Pi 的槽。四次后四个父任务占满槽，但 Python gather 仍在等四个 queued Bi；没有任务能继续释放槽。
- 并发调用是受支持路径：`zig/engine/kernel/bridge.zig:1053-1081` 为每个 host_call 启动独立线程；`python/ptc_worker/sdk/rlm.py:176-177` 的 wait 是异步 RPC。
- **影响**：正常嵌套 fan-in 卡住，只能取消；不需要异常参数、OOM 或高并发服务器场景。
- **建议**：按父任务记录未结束的让槽等待，仅最后一个等待退出时恢复槽。覆盖同父多个并发 wait/collect、子任务需要排队的测试，而不只是串行 gather。

### A-02：Factory 把“已发取消”当成“已退出”，允许新旧 attempt 重叠

- **位置**：`zig/engine/agent/factory_runs.zig:784-791`；终态发布 `:345-355`、`:384-405`。
- **置信度**：高；Factory 与 RLM 两组交叉确认，未做 E2E。
- driver turn 返回后，`runThread` 调用 `killTree`，立即 retire 并清除 `managed_factory_id`。
- `resume` 只检查 driver 标记和 `scheduler.hasActive(previous)`。但 `zig/engine/agent/rlm/scheduler.zig:1583-1593` 先把 task 设为 killed，再发 `child.interrupt()`；`:1609-1615` 的 hasActive 只看逻辑 status。
- 子代理实际仍可能在执行取消处理或清理，要到 `scheduler.zig:1268` 的 kernel.stop、`:1317-1318` 的 child.end/releaseSlot 才退出。
- 因此用户等到 stopped 再 resume，也可能启动新 attempt，而旧节点仍未退出。新 attempt 建立新 root（`factory_runs.zig:329`）；scope 协调只比较相同 owner（`scheduler.zig:236`），不能阻止跨 attempt 重叠。
- **影响**：恢复任务可能与旧节点并发修改同一工作区；“stopped”不代表可安全重试。
- **文档不符**：`docs/factory-activity-rpc.md:74-75` 声称 resume 检查旧 driver 和 child tree 均已退役。
- **建议**：把停止完成或恢复准入绑定到实际 worker/子树退出，而不是 killed 标志。保留 stopping，直到子任务清理完成；不要持有 factory_mutex 等待会回调 Factory 的 worker。
- **测试缺口**：需覆盖“子节点取消后延迟清理，收到 stopped 后立即 resume”，验证两次 attempt 不重叠。

### A-03：`/review` 的 Git 路径仍能执行 fsmonitor hook，未保证只读

- **位置**：`zig/engine/agent/review.zig:37` → `zig/core/git.zig:140-147` → `zig/core/git.zig:54-78`。
- **置信度**：高；Git hook 执行行为已用无文件写入探针验证，完整 `/review` 路径由代码确认。
- review 的 Git 命令直接 `process.run`，没有只读 sandbox，也未关闭 `core.fsmonitor`。`--no-ext-diff` 和 `--no-textconv` 不会禁用 fsmonitor。
- 仓库配置的 fsmonitor shell hook 可由 diff 等读取动作触发，以 daemon 的宿主权限执行。此入口没有按 plan 模式收紧。
- **探针**：
  ```sh
  git --no-optional-locks -c core.fsmonitor='printf "PYLON_REVIEW_READONLY_HOOK_PROBE\n" >&2; false' diff --no-ext-diff --no-textconv --relative --quiet -- .
  ```
  子审阅者观察到 stderr 打印 marker，证明读取 diff 期间确实执行了 hook；探针未配置仓库、未写文件。
- **影响**：用户要求只读 review 时，工作区 Git 配置仍能触发任意宿主命令，绕过该功能的只读预期。
- **文档不符**：`README.md:138` 声称 reviewer 可只读搜索所选源代码树。
- **建议**：review Git 统一关闭 fsmonitor、可选索引写入和懒加载网络行为，并使用符合只读语义的 sandbox。`zig/engine/agent/autonomous_snapshot.zig:8,19-20` 已有部分禁用参数，可复用明确契约，不要只补某一个调用点。
- **测试缺口**：配置仅打印 marker 的 fsmonitor，断言 review 不执行它；再验证 plan/read-only 模式无宿主副作用。

### A-04：自主验收的工具输出被记成真实用户消息，污染安全审核的授权来源

- **位置**：`zig/engine/agent/autonomous.zig:102-106`、`:81-84`。
- **数据流证据**：`zig/engine/session/context_window.zig:211,221,692-704`；`zig/engine/agent/reviewer.zig:43-48,85-95`。
- **置信度**：高；静态数据流。没有声称具体 LLM 一定放行危险动作。
- gate stdout/stderr 被原文拼进 `[autonomous-continuation: gate-failed]`；follow 将整个字符串按 `role=user` 写入。
- `extractRealUserMessage` 不排除该前缀，故内容进入 `user_messages`。安全 reviewer 再把它放入名为 “User messages” 的授权上下文。
- gate 可运行代理刚修改的测试脚本，因此工具/代理控制的文字跨越了“只看用户原话”的来源边界。多次续跑还会占据 reviewer 最近五条消息窗口，挤掉真实用户限制。
- **影响**：reasoning-blind 审核并不只依赖真实用户授权，低信任诊断输出能进入其授权依据。
- **建议**：在消息数据模型中保留来源；合成 continuation 不进入真实用户记录。可用 developer/独立 synthetic 项承载诊断，但不能只靠自然语言提醒模型辨认。
- **测试缺口**：给 gate 输出放入授权式文字，断言 `copyUserHistory` 和 reviewer prompt 都不包含它；同时保留真正的用户更正。

### A-05：工作区快照遗漏锁文件等真实修改，自主验收跳过已经修好的 gate

- **位置**：`zig/engine/agent/autonomous_snapshot.zig:8-11,21-35`；`zig/engine/agent/autonomous.zig:143-149`。
- **置信度**：高；静态路径。
- 快照硬编码排除 `Cargo.lock`、`verification`、`target`、`.vf-prime-agent`、`submission.tar.gz`、`runner_args.log`。status 和 diff 共用这组排除，hash 只覆盖过滤后的输出和其中列出的 untracked 内容。
- 正常依赖修复若仅更新 Cargo.lock，或修复 verification 中的测试，digest 不变。afterAnswer 判为 unchanged，直接走失败续跑，不执行真正的 gate，直到重试/续跑预算耗尽。
- 同一快照也没包含 HEAD/OID：第一次失败时工作树干净，修复后提交使工作树再次干净，两次 status/diff 都空，也会被视为没有变化。
- **影响**：实际已修好的用户任务不能通过验收；注释“Git can prove workspace unchanged”不成立。
- **建议**：去掉评测环境专属的硬编码排除；摘要需涵盖可影响 gate 的工作区内容及基准版本。若无法可靠证明未变，直接重跑 gate，符合 AGENTS.md 的简单、诚实原则。
- **测试缺口**：覆盖只改 Cargo.lock、只改 verification 内文件、修改后 commit 三种验收重试。

### A-06：自主验收只等待直系子代理，孙代理仍运行时也能报告成功

- **位置**：`zig/engine/agent/autonomous.zig:124-149,173-177`；`zig/engine/agent/rlm/scheduler.zig:1090-1092`。
- **置信度**：高；静态正常调用路径。
- `hasActive(s)` 检查整棵 session tree（`scheduler.zig:1609-1615`），但随后 `collect(s, null, ...)` 仅选 `t.owner == s` 的直系子代理。
- 若直系 A 启动孙代理 B 后先完成，collect 会立刻返回，即使 B 仍在改工作区。elapsed 未达到 keep-alive 时不会走再次续跑分支，代码直接运行 gates；通过后返回 passed。
- A 的完成路径不等待 B：`scheduler.zig:1258-1327` 停止的是 A 自己的 kernel，并在 `:1317` 结束 A。
- **影响**：gate 验证的是尚未稳定的工作区；“Autonomous quality gates passed”之后仍可能有孙代理继续改文件。
- **建议**：在 gate 前等待整棵树中应纳入验收的子代理实际结束，明确区分允许独立存在的后台 shell；不要混用整树 active 判断和直系 collect。
- **测试缺口**：A 启动慢速 B 后先结束，验证 B 完成前不跑 gate、不发布成功。

### A-07：文本回合中途 steer 附图不会启用 imageModel，图片被静默省略

- **位置**：`zig/engine/agent/loop.zig:788,815`；`zig/engine/agent/steering.zig:252-256`；`zig/engine/agent/model_routing.zig:247-255,274`。
- **置信度**：高；静态路径。前提是当前模型不支持图片，且用户配置了 imageModel。
- Batch.images 只在回合开始从最后一条 prompt 初始化，或在图片 toolOutput 时更新（`loop.zig:1156`）。
- 中途 `prompt.steer` 的图片由 steering 追加到历史，却未更新该 Batch。下个 model step 虽看到历史有图片，仍因 `!self.images` 返回 `omit_images=true`。
- `model_io.zig:51-61` 把新图变成 “Image omitted for this text-only model.”，而不是切换到视觉模型或向用户报路由错误。
- **影响**：用户在执行中贴截图纠正任务，模型看不到图；配置正确的 imageModel 也无效。
- **文档不符**：`docs/model-routing.md:52-55` 描述附图启用路由，并明确不会以文本重试静默丢弃新图。
- **建议**：把本回合新注入的媒体也纳入 Batch；在 steering 返回新项目范围/媒体信息时更新，不要用整段历史来保持旧回合路由。
- **测试缺口**：`tests/model_routing.test.ts:116-154` 覆盖首条图、后续文本和工具图，未覆盖执行中文本回合的 steer 图。

### A-08：旧回合解锁后再发 idle，可能覆盖新回合的 running 状态

- **位置**：`zig/engine/agent/steering.zig:269-295`；`zig/engine/session/session.zig:827-831`。
- **置信度**：高；静态可行交错，未做竞态实测。
- finish 锁内置 `s.turn.busy=false`，解锁后运行 auto_refine.checkpoint，再发布 `daemon.status=idle`。
- 在解锁与 idle 发布之间，新请求可经 tryBeginPrompt 占据同一 session，并发出 running。随后旧线程发布 idle，事件顺序变为 running→idle，但新回合实际仍执行。
- checkpoint 包含文件读取和锁操作（`zig/engine/agent/auto_refine.zig:67-97`），这不只是两个紧邻指令之间的抽象窗口。
- **影响**：客户端显示状态错误；依赖状态边界的请求会提前完成。TUI 在 `zig/clients/tui/state/state.zig:502-510` 直接据事件写 busy；RPC maintenance 在 `zig/clients/rpc/operations.zig:218-221` 收 idle 即 finish。
- **建议**：将状态事件和回合所有权转换放到一致的串行边界，或给状态带 turn generation 并拒绝过期事件；不能只在发布前做一次无锁 busy 检查。
- **测试缺口**：在释放旧 busy 与发 idle 之间准入新回合，断言旧 idle 不会关闭新回合。

## P2

### A-09：review 和安全 reviewer 的 failover 成功请求按主 endpoint 计费

- **位置**：`zig/engine/agent/review.zig:75`、`zig/engine/agent/reviewer.zig:71`。
- **置信度**：高；静态数据流。
- 两处传给 addUsage 的都是原 cfg，没有用 `TurnResult.usageConfig(cfg)`。
- `zig/engine/llm/responses.zig:347-351` 在备用 endpoint 成功时记录 served_by；`:121-124` 提供 usageConfig 返回实际 provider、base_url 和 tier。主循环已在 `loop.zig:1085-1087` 正确使用它。
- **影响**：fallback 成功时 token 数仍有记录，但 provider/费率和费用归属可能错误。
- **建议**：helper 成功分支统一使用 result.usageConfig(cfg)；添加备用 endpoint 成功后的账单断言。

## P3

无单列清理项。没有把一般 `catch {}`、理论 OOM 泄漏或风格差异凑成缺陷。

## 待确认

### 取消传播是否应越过已完成的中间代理

- `zig/engine/session/manager.zig:247-256` 的 interruptChildren 只在 direct child.isBusy 为真时递归。
- root→P→G 中 P 已完成、G 仍在后台运行时，root interrupt 会跳过 P 的整个分支。`scheduler.zig:1235,1238,1321` 只检查直接 owner 的取消状态。
- 普通停止路径 `steering.zig:325` → `long_tasks.zig:511-515` → Session.interrupt 没有调用 killTree。
- **待确认**：由 session 区域评审员确认后台后代的产品语义及其他停止入口，避免重复计数。若停止承诺覆盖所有后代，应继续遍历 idle 中间节点。

### 已排除的疑点

- auto_refine 不持有 turn，但不能据此认定 Session UAF：已加载 session 不在运行中删除；`zig/engine/runtime.zig:172-180` 先 close/interrupt/stopKernels，再 tasks.wait，最后 sessions.deinit。
- 继承的 delegation Scope 借用父 Task 数据，但 Task 保留到 scheduler teardown，未确认悬空引用。
- 根 inbox.notice 只注入固定计数提示，不含发送者正文；未把该路径报成子代理正文直接伪装用户授权。
- consult 不计入主 session usage 是文档约定，不作为漏计费缺陷。

## 已检查清单

### 全文逐行覆盖（包含独立子审阅者）

- `AGENTS.md`、`README.md`、`zig/README.md`。
- `zig/engine/agent/README.md`、`zig/engine/agent/rlm/README.md`。
- `zig/engine/agent/loop.zig`
- `zig/engine/agent/compaction.zig`
- `zig/engine/agent/context_budget.zig`
- `zig/engine/agent/model_io.zig`
- `zig/engine/agent/model_routing.zig`
- `zig/engine/agent/native_compact.zig`
- `zig/engine/agent/branch_summary.zig`
- `zig/engine/agent/auto_refine.zig`
- `zig/engine/agent/autonomous.zig`
- `zig/engine/agent/autonomous_snapshot.zig`
- `zig/engine/agent/steering.zig`
- `zig/engine/agent/provider_park.zig`
- `zig/engine/agent/reporting.zig`
- `zig/engine/agent/semantic_edges.zig`
- `zig/engine/agent/review.zig`
- `zig/engine/agent/reviewer.zig`
- `zig/engine/agent/review-result.json`
- `zig/engine/agent/review-tool.json`
- `zig/engine/agent/consult.zig`
- `zig/engine/agent/consult_bash.zig`
- `zig/engine/agent/verification.zig`
- `zig/engine/agent/quality_gate.zig`
- `zig/engine/agent/long_tasks.zig`
- `zig/engine/agent/factory_runs.zig`
- `zig/engine/agent/factory_registry.zig`
- `zig/engine/agent/factory_ledger.zig`
- `zig/engine/agent/cron.zig`
- `zig/engine/agent/task_sdk.zig`
- `zig/engine/agent/rlm/scheduler.zig`
- `zig/engine/agent/rlm/history.zig`
- `zig/engine/agent/rlm/delegation.zig`
- `zig/engine/agent/rlm/board.zig`
- `zig/engine/agent/rlm/verification.zig`
- `zig/engine/agent/rlm/child_options.zig`
- `zig/engine/agent/rlm/delivery.zig`
- `zig/engine/agent/rlm/family.zig`
- `zig/engine/agent/rlm/inbox.zig`
- `zig/engine/agent/rlm/messaging.zig`
- `zig/engine/agent/rlm/retirement.zig`
- `zig/engine/agent/rlm/runtime_scheduler.zig`
- `zig/engine/agent/rlm/session_controls.zig`
- `zig/engine/session/task_control.zig`、`zig/engine/session/turn_controller.zig`。
- `zig/daemon/worker_close.zig`、`zig/core/fs.zig`、`zig/core/factory_prompt.zig`、`zig/core/git.zig`。
- `python/ptc_worker/sdk/factory_runs.py`、`python/ptc_worker/sdk/tasks.py`、`python/ptc_worker/sdk/rlm.py`、`python/ptc_worker/rpc.py`。
- `tests/model_routing.test.ts`、`tests/context_budget.test.ts`、`tests/turn_harness.test.ts`、`docs/model-routing.md`、`package.json`。

### 为证据链局部阅读，不计作全文件覆盖

- `zig/engine/session/session.zig`、`context_window.zig`、`manager.zig`、`event_log.zig`。
- `zig/engine/runtime.zig`、`zig/engine/kernel/bridge.zig`、`zig/engine/kernel/tools.zig`。
- `zig/engine/llm/responses.zig`、`zig/core/process.zig`、`zig/core/protocol/launch.zig`、`zig/core/protocol/commands.zig`。
- `zig/daemon/dispatch_sessions.zig`、`dispatch_turns.zig`、`server.zig`。
- `zig/clients/tui/state/state.zig`、`zig/clients/rpc/operations.zig`、`tests/helpers/daemon-client.ts`。
- `python/ptc_worker/sdk/factory.py`、`factory_graph.py`。
- `docs/factory-activity-rpc.md`、其他 Factory 文档相关段落、`docs/heartbeat.md`、`docs/side-questions.md`。
