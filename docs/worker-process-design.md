# Supervisor 与 worker 进程

状态：根会话级隔离和崩溃重启已实现（2026-12-16）。子 Agent 仍在其根会话的 worker 内运行，见第 8 节。

## 1. 目标与边界

`pylond` 由「单进程多线程托管全部会话」改为与 Prime Agent 相同的 supervisor 加 worker 结构：

- **supervisor**（`pylond`，[supervisor.zig](../zig/daemon/supervisor.zig)）：持有 home 锁、客户端 socket 和 pid 文件，负责把连接路由到 worker，记录每个根会话由哪个 worker 写入，并启动、监督和重启 worker。它不运行 agent 循环，也不调用模型。
- **worker**（同一个可执行文件，以 `--worker-socket` 启动）：运行完整的引擎（[Runtime](../zig/engine/runtime.zig) 和 [DaemonServer](../zig/daemon/server.zig)），负责 agent 循环、LLM 调用、journal 写入、Python 内核和工具执行。客户端打开的每个根会话都在自己的 worker 中运行。
- **Python 内核**：仍是 worker 的子进程，每个会话一个。

可靠性只做到「隔离加崩溃重启」：

| 做 | 不做 |
|---|---|
| 一个 worker 崩溃不影响其他根会话 | supervisor 重启后接管（adopt）仍在运行的 worker |
| 崩溃后向客户端报告真实原因 | worker 描述符落盘、worker 重新注册 |
| 按退避重启，从 journal 和内核快照恢复 | 客户端凭票据直连 worker |
| supervisor 退出时 worker 随之退出 | 跨机器或分布式 supervisor |

客户端协议不变。TUI、CLI、ACP、RPC 和 A2A 仍然连接同一个 Unix socket，发送同样的命令。`exec --ephemeral` 使用的临时 daemon（`--temporary-state`）只在内存中保存历史，因此保持单进程。

## 2. 改造前：哪些地方依赖「同一个进程」

[Runtime](../zig/engine/runtime.zig) 是进程级共享状态。会话之间的协作直接靠指针和进程内锁完成。统计范围为 `zig/engine` 与 `zig/daemon`，不含测试：

| 耦合 | 规模 | 处理方式 |
|---|---|---|
| 子会话通过 `*Session` 访问父会话与根会话 | `.parent` 166 处，`.root()` 57 处 | 整棵会话树留在同一个 worker，不需要改 |
| 全局 RLM 调度器、4 个并行槽位 | 2273 行 | 同上，槽位按 worker 计 |
| 会话注册表与跨会话查找 | `rt.sessions.` 80 处 | 加载前先向 supervisor 认领（第 4 节） |
| `sessions/index.json`、`config.json` 的读改写 | 进程内锁 | 改为文件锁，并在锁内重新读取 |
| 跨根会话的消息、目录、心跳和 Factory 记录 | 若干模块 | 由 supervisor 转发命令，或读取磁盘状态（第 5 节） |

## 3. 连接路由

客户端连到 supervisor 后，先被绑定到一个空闲 worker（lobby）。supervisor 为每个绑定打开一条到 worker 私有 socket 的连接，第一行是握手 `{"type":"_sv.conn","token":…,"state":…}`。其中 `state` 的格式与 `workspace.select` 的 payload 相同，包含工作区、launch 选项和通知开关。

客户端的命令逐行转发。worker 每处理完一行，就在同一条连接上回一个控制帧。供 supervisor 内部使用的 `_sv.*` 帧不会转给客户端：

| 帧 | 含义 |
|---|---|
| `_sv.done` | 这一行已在本 worker 处理完，可以发送下一行 |
| `_sv.move {root, lines, state}` | 把连接改绑到 `root` 的 owner（`root` 为空时绑到新 worker），并在那里依次执行 `lines` |
| `_sv.delegate {root, line, state}` | 在 `root` 的 owner 上临时执行这一行并转发它的回复，连接的绑定不变 |
| `_sv.attached {session, root}` | 记录客户端当前附着的会话，用于崩溃后重新打开 |

由于控制帧和普通回复走同一条有序连接，换绑时不会丢失或打乱先前的输出。逐行转发与原先 `clientLoop` 逐行处理的语义一致。

哪些命令会触发换绑：

- **`move`**：worker 发现客户端要打开的根会话属于别人时发出。触发命令有 `session.attach`、`session.create`、`session.fork`、`session.import` 和 `plan.implement`，以及在 `attach` 时发现目标是本 worker 刚创建的副本。worker 已有主会话时，`session.create` 会带着继承来的 `mode` 直接换到新 worker。
- **`delegate`**：其他命令只是顺带访问了别的根会话，比如归档、重命名、定时任务和心跳管理、消息控制、Factory 的停止与恢复。这类命令改用 `delegate`。

## 4. 根会话归属

supervisor 记录每个根会话由哪个 worker 写入，并在 worker 的控制连接（`_sv.worker`）上回答以下请求：

| 请求 | 用途 |
|---|---|
| `_sv.claim {root, exclusive}` | 登记写入者。独占认领（客户端打开会话）只在 worker 没有其他根会话时批准 |
| `_sv.owner {root}` | 判断根会话是否由其他 worker 写入，即使它还没有写盘 |
| `_sv.roots` | supervisor 向其他 worker 发 `_sv.describe`，合并它们服务的根会话（标题、状态、是否忙） |
| `_sv.ensure {root}` | 让 owner（必要时新建 worker）加载根会话，从而恢复定时任务和未读邮件 |
| `_sv.release {root}` | 本 worker 卸载了刚创建的副本 |
| `_sv.config_changed` | 通知其他 worker 重新读取 `config.json`，并推送 `config.snapshot` |

引擎通过 [ownership.Link](../zig/engine/session/ownership.zig) 使用这些能力。`Runtime.owner_link` 为空时（standalone 模式和单元测试）进程拥有全部会话，行为与改造前相同。

[SessionManager.get](../zig/engine/session/manager.zig) 打开不在本进程的会话树前会先认领。客户端命令中的加载使用独占认领，后台加载使用非独占认领。认领失败时记录重定向，由 `handleClientFrame` 决定发 `move` 还是 `delegate`。重定向期间，本 worker 对该连接的错误回复会被丢弃。

## 5. 跨 worker 的状态

| 状态 | 处理方式 |
|---|---|
| `sessions/index.json` | 每次读写都持 `index.json.lock`，并在锁内重新读取（[store.zig](../zig/engine/session/store.zig)） |
| `config.json`、`settings.json` | `patchConfigJson` 持文件锁；写入后由其他 worker 重新加载 |
| shadow git | 原本按会话使用独立 index 和 ref，无需修改 |
| 活跃根会话目录（`session.list` 的 catalog/active/manager 视图、`rlm.agents`、选择器） | 合并 `_sv.roots` 返回的其他 worker 的行 |
| 定时任务和心跳目录 | 其他 worker 的根会话从磁盘读取 `long-tasks.json`；修改操作转交 owner |
| 跨根会话的消息 | 发送方 worker 以普通客户端身份把 `_sv.deliver` 发给 supervisor，由收件人的 owner 写入 inbox 并唤醒 |
| 对全部活跃会话的消息控制 | 本地会话直接处理，其他会话通过 `rlm.messages` 转交 owner |
| Factory 运行记录 | 状态转换持 `factory-runs.lock`；driver 在其他 worker 运行时视为仍在运行，停止和恢复交给 driver 所在的 worker |
| 删除已保存的会话 | 拒绝删除其他 worker 正在服务的根会话 |

## 6. 崩溃与重启

**worker 意外退出**：supervisor 的 `waitpid` 线程记录退出原因，并处理它写入的每个根会话。

1. 计算退避：1、2、4、8、16 秒。同一根会话 10 分钟内崩溃 5 次后不再自动重启，记为放弃。
2. 延迟到期后，由新 worker 加载该根会话，这会恢复它的定时任务和未读邮件。
3. 附着在这个根会话上的客户端先收到 `system.notice`，内容包括退出原因和「正在从已保存的历史重新打开」。等新 worker 就绪后，supervisor 替客户端重新执行 `session.attach`，客户端会收到一次完整的回放。
4. 进行中的回合会中断，未写盘的新会话会丢失：新 worker 加载失败时回报 `_sv.unavailable`，supervisor 不再等待它，客户端立即收到「没有可加载的历史」的提示。放弃重启时，客户端会收到提示，并被绑回 lobby。

**supervisor 退出**：worker 的控制连接一断开，worker 就立即退出（退出码 70），不做有序关闭，因为新的 supervisor 可能马上加载同一批 journal。内核在 stdin 关闭后自行退出。重启后的恢复逻辑会把未完成的子任务标记为「Daemon stopped before the task finished.」。

**空闲退出**：一个 worker 连续 5 分钟满足以下条件就正常退出：没有客户端连接，没有运行中的回合，没有存活的内核，没有子任务或待执行的定时任务。存活的内核也算作工作，因为退出会丢失其中的 Python 变量。只被 CLI 查询过一次的根会话也因此不会长期占用一个进程。正常退出不会触发重启。如果某条命令恰好发往一个正在退出的 worker，supervisor 会把这行重新交给 lobby 路由。

**有序关闭**：supervisor 收到 SIGTERM 后先断开客户端，再向 worker 发 SIGTERM。worker 照常保存状态并停止内核。超过 10 秒仍未退出的 worker 会被 SIGKILL。

## 7. 进程与资源

- worker 私有 socket 放在 `<socket 所在目录>/pylond-workers/<supervisor pid>-<id>.sock`，目录权限为 0700。握手 token 通过环境变量 `PYLON_WORKER_TOKEN` 传入。`status` 不会把这些 socket 误认成独立的 daemon。
- 沙箱只由 supervisor 探测一次，结果通过 `--sandbox` 传给 worker。
- 每个 worker 为默认工作区启动自己的 MCP 连接。并行打开的根会话越多，stdio MCP server 进程也越多。
- 每个 worker 的 auto refine 槽位、RLM 并行槽位和长任务驱动线程各自独立。

## 8. 与 Prime 的差异和后续工作

Prime 的子 Agent 也是独立的 worker 进程。在 Pylon 里，`rlm.spawn` 派生的子会话仍以线程形式运行在其根会话的 worker 中。原因如下：

- 子会话对父会话和根会话的直接访问超过 220 处。
- RLM 调度器（任务表、并行槽位、collect/wait、家族消息、写入范围和 Factory 端口）整体建立在进程内对象之上。

把它们拆成跨进程协议，需要把调度器分成 supervisor 侧的任务注册表和 worker 侧的门面，并把审批路由到根会话的 worker。这是下一阶段的工作。目前的隔离粒度是**会话树**：一个子 Agent 崩溃会连带它的根会话 worker，而其他根会话不受影响。

其他已知差异：

- worker 不会在 supervisor 重启后被接管。
- 活跃会话目录依赖其他 worker 在 2 秒内响应，超时的 worker 不会出现在结果里。
- `exec --ephemeral` 仍是单进程。

## 9. 验证

- [tests/supervisor_workers.test.ts](../tests/supervisor_workers.test.ts) 覆盖三个场景：
  - 两个根会话分别在不同的 worker 中运行。`kill -9` 其中一个后，另一个正在流式输出的回合照常完成，被杀的会话收到通知并自动重新打开。
  - 客户端打开另一个根会话后，连接被换绑到它的 worker。
  - 停止 supervisor 后，所有 worker 和内核都退出。
- 已有的 E2E 测试全部经由 supervisor 运行，覆盖了 fork、导入、计划实施、跨根会话消息、Prime RPC、心跳与定时任务目录和 Factory。
