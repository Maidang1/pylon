# C — Python 内核桥接与 LLM 客户端评审

## 概述

- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`，2026-12-16。评审开始时工作树干净。
- 范围：`zig/engine/kernel/`、`zig/engine/llm/`；沿调用链只补查关联的 Python transport、文件发布、任务等待与生命周期代码。
- 当前确认 **P0：0，P1：4，P2：1，P3：1**。问题集中在 host call 取消、原生进程输出、内核回收与 symlink 写入。
- 本报告的四条 P1 均为**代码路径证明**，不是已运行端到端复现。下列最小用例是复现步骤，不表示已经执行。
- 本评审只运行了现有 `python3 -B -m unittest python.tests.test_runtime.TestPtcRuntime.test_async_cancellation_reaches_host -v`，1 项通过；它只证明 Python 发出取消帧，不覆盖宿主等待是否退出。全量构建/测试由主评审统一执行。
- 没有改源码、常量或提交。没有套用旧评审结论。SDK 创建的持久 shell 按设计允许跨 kernel 存活，不计为泄漏。

## P0

未确认本区域存在 P0。

## P1

### C-1：取消 `rlm.wait` 没有取消宿主等待，持续占用 host call 配额

**位置**：`zig/engine/kernel/tools.zig:275`、`:824-829`；`zig/engine/kernel/bridge.zig:1038-1047`、`:1064-1071`。

**证据 / 调用链**：

1. `python/ptc_worker/sdk/rlm.py:176-177` 将 `wait` 发为异步 `rlm.wait`。
2. Python task 被取消时，`python/ptc_worker/rpc.py:135-145,164-170` 发 `host_cancel`，不是整场 session interrupt。
3. bridge 收到该帧只取消 `InflightCall.token` 并唤醒审批等待；不通知 scheduler。
4. `tools.zig:275` 调 `scheduler.wait(c.s,id)`，不传 `c.token`。`background=False` 的 spawn 也走同样等待。
5. `zig/engine/agent/rlm/scheduler.zig:1432-1448` 只检查 `owner.isCancelled()`，并无限期等待 scheduler condition。单个 host call 的取消不会设置该 session 标志。
6. host worker 必须等 `dispatch` 返回后才注销（`bridge.zig:1104-1106,1128`）；仍然计入最多 16 个 inflight calls。

**影响**：常见的 `asyncio.wait_for(rlm.wait(handle), timeout)` 在 Python 侧超时，但 Zig 线程会继续等目标结束。对同一个长任务重复超时 16 次后，新的 `fs.read`、`mcp` 等 SDK 请求都会被拒为 “Too many concurrent host calls”。只取消等待，不应取消被观察的后台任务，但必须释放等待线程。

**最小场景**：创建一个长时间运行的后台 shell / 子 agent；连续 16 次 `await asyncio.wait_for(rlm.wait(handle), 0.05)`，捕获 `TimeoutError`；随后 `fs.exists(".")`。目标尚未结束时，最后一步会耗尽 host call 配额。

**建议**：将 call token 传到 wait 及 gather/foreground spawn 的等待链；condition wait 要能因该 token 取消而醒来。不要通过取消整个 session 或杀后台任务来代替“取消等待”。

**测试缺口**：`python/tests/test_runtime.py:83-96` 只检查发出了 `host_cancel`；`tests/e2e_daemon.test.ts:946-965` 检查的是整场 interrupt + collect，不能证明单个 wait 的取消有效。补真实 bridge 端取消后可继续调用 SDK 的用例。

**严重度 / 置信度**：P1 / 高。

### C-2：stderr 先按整行无界缓存，无换行输出丢失或串到后续 cell

**位置**：`zig/engine/kernel/bridge.zig:936-953`、`:967-981`、`:728-754`。

**证据 / 调用链**：

- `stderrLoop` 使用 `std.Io.Writer.Allocating`，每次 `streamDelimiter(...,'\n')` 完成后才调用 `handleStderr`。Zig 0.17.1 的此 API 等到换行或 EOF，且没有长度上限。
- 8 KiB `stderr_tail` / 16 KiB `child_output` 限制都在后续 `handleStderr` 才应用，因此并未限制前面的整行缓存；`clearRetainingCapacity` 还会保留最大容量。
- `python/ptc_worker/runtime.py:494-510` 把原生 fd1 重定向到 fd2；该 pipe 在常驻 worker 存活期间不产生 EOF。
- `exec_result` 的处理只完成 pending exec（`bridge.zig:1034-1035`），不 flush stderr 的未终止行；结果只取已经进入 `child_output` 的字节。
- 晚到 stderr 按当时的 `current_exec` 归属，而不是写入它的 cell（`:973-981`）。

**影响**：`os.write(2,b"diagnostic")` 或 `printf` 无换行输出在该 cell 的实时 UI 和模型返回中都看不到；下一 cell 写换行后，旧内容可能归到新 cell。处理大文件、二进制或单行 JSON 的原生程序可让 daemon 分配并长期保留整个输出行，绕过文档所描述的输出上限；不需要高并发或恶意输入。

**最小场景**：第一 cell `import os; os.write(2,b"first")`，第二 cell `os.write(2,b"second\n")`。第一条 exec result 没有 `first`；后一条可能显示 `firstsecond`。将第一段替换为大块无换行字节即可观察无界缓存。

**建议**：stderr 是原始字节流，不是 NDJSON，不应按行缓冲。按固定大小 chunk 读取并立即应用现有字节上限。若要求返回的输出严格属于当前 cell，还需明确处理两个独立 pipe 的结束同步，而不是依赖调度先后。

**测试缺口**：`tests/e2e_daemon.test.ts:1079-1087` 的原生 fd 写入都带换行，并且只检查 Python 返回值，未断言子进程输出。补无换行输出、跨 cell 归属及单行容量限制测试。

**补充核查**：正常 Python stdout 和 stderr 都发 delta（`runtime.py:356-361,121-142`）；bridge 也把已读到的原生输出发为 `stream=stderr` 的 delta（`bridge.zig:984-992`）。不能把“所有 delta 只有 stdout”当成 TUI 缺陷。

**严重度 / 置信度**：P1 / 高。

### C-3：脱离 worker 进程组、继承 stderr 的子进程会阻塞 kernel 回收

**位置**：`zig/engine/kernel/bridge.zig:413-427`，重点 `:416-417`。

**证据 / 调用链**：

1. bridge 创建 worker 时 `.pgid = 0`（`:154-164`）。
2. `reapLocked` 只 `killGroup(self.pid)`；`zig/core/process.zig:31-32` 实际只发送 `kill(-pgid,SIGKILL)`，不覆盖另建 session 的后代。
3. 随后无期限等 `readers_running == 0`。stderr reader 只有读到 EOF / I/O 错误才退出（`bridge.zig:936-953`）。
4. `subprocess.Popen(...,start_new_session=True)` 的后代不在该 pgid；如果沿用 fd1/fd2，仍持有 worker 的 stderr pipe，因此 worker 被杀后 reader 不会 EOF。
5. `ensureStarted` 在启动前持有 `start_mutex` 调用此回收（`:119-124`）；`stopInner` 的 2 秒 grace 结束后也进入相同等待（`:455-464`）。daemon 退出依次停止 kernels 后才等任务（`zig/engine/runtime.zig:170-179`）。

**影响**：本地启动 detached server 是正常原生 Python 用途。该进程一旦继承 stderr，内核重启、权限 profile 切换、停止会话乃至 daemon 正常退出都可能等待它结束，而不是遵循 2 秒停止 grace；常驻服务使等待永久持续。

**最小场景**：在 full_access cell 中 `p = subprocess.Popen(["sleep","600"],start_new_session=True); os._exit(3)`；下一次 cell 启动会停在 reap，直到 sleep 结束或手工停止。即使不崩溃，正常 stop 也会走到相同等待。

**建议**：回收原始 worker 后，stderr reader 应有明确终止机制，不能只靠所有继承者关闭 pipe。可沿用现有 `process.zig` 的 post-kill drain 上限思路，配合可取消的读取；kernel-local、非持久 SDK 子进程另需由其创建层保证强杀清理。不要把用户明确要求持久的 shell 一并杀掉。

**测试缺口**：`bridge.zig:1306-1308` 的已有退出 fixture 创建 `sleep` 但没有 `start_new_session=True`，所以它仍在 worker 组中，覆盖不到此路径。

**去重说明**：`python/ptc_worker/sdk/terminal.py:29-39,82-85` 已有独立 EOF watchdog，普通 `sh.start` 不能按同样理由报泄漏；Factory Python 节点独立进程的强杀泄漏由 H 区域评审负责，本条只报 bridge 的无期限 reader 回收。

**严重度 / 置信度**：P1 / 高。

### C-4：编辑文件 symlink 时覆写链接本身，却报告目标内容已更新

**位置**：`zig/engine/kernel/tools.zig:489-517`、`:441-465`。

**证据 / 调用链**：

- `resolvePath` 返回 lexical `full` 与 canonical `real` 两个路径（`zig/engine/policy/policy.zig:261-271`）。
- `editReplace` 对 `rp.full` 读原内容，正常 open 会跟随文件 symlink；审批 diff 和旧内容检查都基于目标内容。
- 发布更新仍传 `rp.full`，不是 `rp.real`（`tools.zig:517`）；`fs.write` 同样如此（`:465`）。
- `zig/core/fs.zig:33-45` 将临时普通文件 `rename` 到传入路径。rename 替换最后一个路径分量，不跟随该分量的 symlink。
- 最终函数无条件返回 `ok:true` / `replaced`（`tools.zig:519`）。

**影响**：仓库中的配置文件链接、共享说明文件链接等会被静默变成普通文件。模型以为改了目标，实际上目标原文件仍是旧内容。此问题不依赖并发或审批期间路径切换。

**最小场景**：已有 `target` 内容为 `old`，`link -> target`。调用 `edit.replace("link","old","new")`；操作返回成功，`link` 变为内容 `new` 的普通文件，`target` 仍为 `old`。

**建议**：确定并统一 SDK 的 symlink 语义。若支持编辑目标，就按审批时确认的 canonical 目标做原子发布，并使 rewind 的记录路径一致；若不支持，写入前明确拒绝文件 symlink，不能在读取时跟随、写入时悄悄替换。

**测试缺口**：当前所见 symlink 测试检查目录逃逸/拒绝，没有验证通过文件 symlink 的成功编辑是否保留链接及修改目标。

**严重度 / 置信度**：P1 / 高。

## P2

### C-5：LLM README 把 `response.incomplete` 也写成可成功结束

**位置**：`zig/engine/llm/README.md:19`；实现 `zig/engine/llm/responses.zig:782-807`。

README 将 `response.completed`、`response.incomplete`、`[DONE]` 并列为返回 `.ok` 前的终止事件；实际 `response.incomplete` 或 status=incomplete 必然返回失败消息，且不会设 `finished=true`。这里应保留代码的“截断不能冒充成功”行为，修正文档，避免调用者把 provider 截断当成可执行完整结果。置信度高。

## P3

### C-6：LLM README 的 SSE 模块链接已过时

**位置**：`zig/engine/llm/README.md:15,22,27`；实际 import 为 `zig/engine/llm/responses.zig:2`。

文档仍指向本目录 `sse.zig`，实际 parser 已迁至 `zig/core/sse.zig`。更新相对路径为 `../../core/sse.zig`。这只影响导航，不影响运行。置信度高。

## 待确认

- **审批期间目录链接切换**：`tools.zig:438-458` 在审批前计算边界，审批后 `changedSince` 只比较内容，再向 lexical 路径发布。内容相同或原本均不存在时，中间目录切换为外部链接仍能绕过内容检查。代码路径已与 D 区域交叉核对；由 D 统一评估权限影响并汇总，本报告不重复计数。
- **快照时序不额外报 bug**：普通 root turn 开始前存在 `rewind.beginTurn -> kernel.waitSnapshot`（`zig/engine/session/rewind.zig:24-28`），不能仅凭 `snapshotNowTimeout` 清 dirty 就断言所有下一轮都会漏快照；如要研究后台任务修改 namespace，需要另做稳定复现。
- **LLM 连接取消限制不重复报**：不能只看到 HTTP request 建连早于 `Cancel.bind` 就断言新回归；Codex WebSocket 语义上报缺口也有明确文档边界。未核实的新 provider 行为不列为 P1。
- **Bedrock helper 的禁用工具语义**：`zig/engine/llm/bedrock.zig:115-125,142-148` 在 `with_tools=false` 但历史含调用时仍声明工具；compaction helper 经 `zig/engine/agent/model_io.zig:161-179` 若再次收到调用，会返回 `MissingHelperAnswer`。未验证真实 Converse provider 的禁用语义和触发结果，不列为已确认缺陷。

## 已检查清单

### 完整读取（本评审）

- `AGENTS.md`、`README.md`
- `zig/engine/kernel/README.md`
- `zig/engine/kernel/bridge.zig`（含全部测试）
- `zig/engine/kernel/tools.zig`（含全部测试）
- `zig/engine/kernel/session_kernel.zig`
- `zig/engine/kernel/bash_notices.zig`
- `zig/engine/kernel/harness_state.zig`
- `zig/engine/kernel/remote_services.zig`
- `zig/engine/llm/README.md`
- `zig/engine/llm/models.zig`
- `zig/engine/llm/provider_retry.zig`
- `zig/engine/llm/failover.zig`
- `zig/engine/llm/context_limits.zig`
- `zig/engine/llm/pricing.zig`
- `zig/engine/llm/semantic_request.zig`
- `zig/engine/llm/bedrock.zig`
- `zig/engine/llm/codex_websocket.zig`
- `zig/engine/session/kernel.zig`
- `zig/core/tasks.zig`
- `zig/core/fs.zig`
- `zig/engine/extensibility/hooks/tool_use.zig`
- `python/ptc_worker/runtime.py`
- `python/ptc_worker/rpc.py`
- `python/ptc_worker/sdk/rlm.py`
- `python/ptc_worker/sdk/fs.py`
- `python/ptc_worker/sdk/edit.py`
- `python/ptc_worker/sdk/sh.py`
- `python/ptc_worker/sdk/factory_python.py`
- `tests/fixtures/session-daemon.ts`

### 按调用链读取关键函数 / 测试

- `zig/core/process.zig`：CancelToken、killGroup、post-kill drain 路径。
- `zig/engine/runtime.zig`：deinit 生命周期。
- `zig/engine/session/session.zig`：end、interrupt、isCancelled、kernel 销毁调用点。
- `zig/engine/session/manager.zig`：stopKernels / deinit。
- `zig/engine/session/rewind.zig`：beginTurn、undo 的快照调用点。
- `zig/engine/agent/rlm/scheduler.zig`：gather、wait、slot yield/resume、killTree / killAll。
- `zig/engine/policy/policy.zig`：ResolvedPath、resolvePath 及 symlink 测试。
- `zig/core/protocol/frames.zig`：JSON 字符串和 payload 编码。
- `python/ptc_worker/sdk/terminal.py`：启动、watchdog、reader/stop 边界。
- `python/ptc_worker/sdk/bash_process.py`：PersistentProcess.launch。
- `python/tests/test_runtime.py`：输出上限、单 host call 取消测试。
- `tests/e2e_daemon.test.ts`：RLM collect interrupt、kernel crash/revive/fd 输出测试。
- `tests/questions.test.ts`、`tests/rlm_coordination.test.ts`、`tests/agent_observe.test.ts`、`tests/helpers/daemon-client.ts`：取消与真实 daemon fixture 路径；不是全文件审查。

### LLM 流式解析复核

由独立子评审全文检查 `responses.zig`、`anthropic.zig`、`chat_completions.zig`、`google.zig`、`bedrock.zig`、`bedrock_stream.zig`、`bedrock_auth.zig`、`codex_websocket.zig`、`websocket_client.zig`、`responses_history.zig`；当前未确认 P0/P1。未将外部 provider 的猜测行为算作缺陷。

独立子评审还完整读取：`zig/core/sse.zig`、`zig/core/image_url.zig`、`zig/core/protocol/transport.zig`、`zig/engine/llm/mistral.zig`、`zig/engine/agent/semantic_edges.zig`、`zig/engine/agent/review.zig`、`zig/engine/session/turn_controller.zig`；`docs/bedrock.md`、`docs/chat-completions.md`、`docs/gemini.md`、`docs/codex-responses.md`、`docs/transport-worker.md`、`docs/edges-worker.md`；`tests/bedrock.test.ts`、`tests/transport_worker.test.ts`。局部追读 `model_io.zig`、`loop.zig`、`compaction.zig` 的 helper 调用链。
