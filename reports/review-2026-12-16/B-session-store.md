# B：会话、日志与回滚评审

## 概述

- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。评审时工作区无源码改动。
- 范围：完整阅读 `zig/engine/session/` 的 30 个文件；沿调用关系核对分支摘要、压缩、撤销入口、权限切换入口和宿主写文件路径。
- 结论：**P0 0 项、P1 4 项、P2 1 项**。主要问题是压缩后复制会话丢上下文，以及撤销恢复和权限配置的持久化顺序。
- 验证方式：以下均为**代码路径证明，未做动态故障注入或实测复现**。没有修改源码、创建测试或重复执行全量测试。构建与全量测试由主评审统一负责。
- 假设：同一用户可以同时打开 TUI 与 CLI/RPC 连接；本地文件恢复可能遇到权限错误、磁盘空间不足等真实错误。未假定恶意修改 owner-only 日志、随机位翻转或高并发服务流量。
- 未修改常量。本文提到的 20/50 个快照保留上限均为现有值。

## P0

未确认达到 P0 的问题。

## P1

### B-01：压缩后的 fork 和 JSONL 导入丢失保留消息

**严重度：P1；置信度：高；证据类型：代码路径证明。**

**位置**

- `zig/engine/session/archive.zig:13`：`Row.compaction` 只有摘要字符串。
- `zig/engine/session/archive.zig:74-80`：捕获 `.compaction` 时只读取 `summary`，丢弃 `retained`。
- `zig/engine/session/archive.zig:109-113`：本地 fork 同样先捕获、再解码这个有损格式。
- `zig/engine/session/archive.zig:221-225`：只有 Prime 全树导入的 `import_tree.retained` 能恢复尾部；普通 fork、Pylon JSONL 导入写回摘要后结束。
- `zig/engine/session/context_window.zig:148-159`：重建遇到 compaction 先清空历史，再追加摘要和 `retained`。

**触发路径与影响**

压缩并非把所有消息都写进摘要。`zig/engine/agent/compaction.zig:237-240` 将最近的 `tail.items` 单独传给 `appendCompactionWindow`；`context_window.zig:255-262` 也把它们加入当前模型历史。

假设当前历史为 `早期消息 → 最近消息 B → compaction(summary=A, retained=[B])`。正常重开得到 `[A, B]`。执行 `/fork` 后，归档仍保留 B 的旧 item，但只写出 `compaction=A`。新会话重建时先读 B，随后被 compaction 清空，最终只剩 A。若 B 包含最近指令、工具调用和结果，新会话继续运行时会失去这些信息。

普通 JSONL 导出再导入，以及从 Pylon 原始日志导入，也会经过同一转换。`session_file.zig:142` 调用 `archive.fromJournalPath`，仍复用该捕获逻辑。

**建议**

让 compaction 的交换记录保留 `retained`，并在本地 fork 与导入时原样恢复。原生 provider 状态是否跨会话转移应单独决定，不应因此删掉可移植的最近消息。增加真实 compaction 后 fork、导出再导入的上下文等价测试。

**现有测试缺口**

`tests/session_actions.test.ts:49-64` 使用的是摘要在前、工具 item 在后的人工归档，未覆盖当前实现把尾部嵌在 compaction 内的格式，因此无法发现此问题。

### B-02：文件恢复失败仍删除 pending，无法重启续做

**严重度：P1；置信度：高；证据类型：代码路径证明。**

**位置**

- `zig/engine/session/rewind.zig:277-281`、`344-347`：`apply` 返回后，无条件 `deletePending`。
- `zig/engine/session/rewind.zig:443-447`：文件恢复错误被转换成 `Applied.files_failed=true`，不向调用者返回错误。
- `zig/engine/session/shadow_git.zig:502-526`：先删除目标不需要的路径，再分批 checkout；checkout 失败时，前面的删除和成功批次已经生效。
- `zig/engine/session/rewind.zig:593-602`：重启恢复路径遇到同类错误却会保留 pending，可见正常路径与恢复路径的处理不一致。

**触发路径与影响**

选中恢复文件的 undo/redo，journal 先提交新分支。随后恢复过程中，如 checkout 因权限或磁盘空间失败，会留下部分恢复的工作区。`apply` 仍停止旧内核并切换快照，调用者随后删除 pending。用户虽能看到失败提示，但重启后已没有待恢复操作，文件与会话无法按原事务继续对齐。

redo 更明显：它保留用户在 undo 后的编辑所需的 `files_from/files_to` 只记录在 pending 中（`rewind.zig:325-326`、`521-524`）；删除 pending 会丢失这次合并的恢复目标。

**建议**

只有文件和内核状态切换成功后才删除 pending。失败时保留操作及合并目标，返回明确的部分失败状态。同步修复 B-03，避免失败提示或其他日志条目让保留的 pending 被误判为未提交。增加“删除已完成、checkout 失败、修复环境后重启续做”的测试。

### B-03：undo/redo 后追加元数据会让已提交的恢复被当成未提交

**严重度：P1；置信度：高；证据类型：代码路径证明。**

**位置**

- `zig/engine/session/rewind.zig:232`、`265-277`：先写 pending、提交 undo，再恢复文件；此间并未持续持有日志锁。
- `zig/engine/session/rewind.zig:568-575`：默认退出时删除 pending，且只接受 `pending.entry == journal.leaf()`。
- `zig/engine/session/session.zig:449-456`：rename 只持有状态锁及单次 append 的日志锁，不要求会话 idle。
- `zig/daemon/dispatch_sessions.zig:87-93`：另一连接可以按 session ID 对正在撤销的会话 rename。

**可达时序**

1. undo 写 `pending.entry=U`，追加 undo U，释放日志锁。
2. 文件恢复尚未完成时，另一连接执行 rename，追加 `session_info M(parent=U)`。
3. daemon 此时退出或崩溃。
4. 重开时日志 leaf 为 M。U 已经提交且仍在当前分支，但 `recoverPending` 在第 575 行直接返回，第 569 行删除 pending。
5. 对话保留撤销后的路径，文件可能只恢复了一部分，内核状态也可能仍是撤销前状态。

权限模式修改等不占用 turn 的元数据追加也有同样效果。该问题不依赖并行模型回合或损坏日志。

**建议**

根据 pending 对应 entry 是否已写入并属于当前有效路径判断是否提交，而不是要求它恰好是最后一条。明确处理其后的元数据/提示事件；也可在恢复提交期间暂停这些会话变更，但不需要给所有会话增加复杂事务层。

**现有测试缺口**

`tests/rewind_workspace.test.ts:96-125` 人工补写 pending 后测试部分恢复与离线冲突，但始终让 undo 保持 leaf，没有覆盖后续 rename/session_info。

### B-04：权限模式变更与落盘顺序可反转

**严重度：P1；置信度：高；证据类型：代码路径证明。**

**位置**

- `zig/engine/session/approval_gate.zig:101-114`：锁内修改 policy，释放根会话锁后才调用 `persistModeChange`。
- `zig/engine/session/approval_gate.zig:117-125`：持久化使用调用方传入的 mode，而非一份与内存变更原子提交的状态。
- `zig/engine/session/session.zig:228-229`：重开时直接采用日志折叠出的 mode。
- `zig/engine/session/journal.zig:416-418`：按写入顺序覆盖 mode，最后写入者生效。

**可达时序与影响**

两个连接修改同一根会话：A 在锁内设为 `full_access` 后被切走；B 在锁内设为 `plan`，并先写入 plan；A 恢复后才写入 full_access。实时权限是 plan，重启后却成为 full_access。

这不是 seq 分配缺锁：日志锁能串行写入，但串行的是已经反转的提交顺序。用户最后看到的限制模式与恢复后的权限不一致。

`setSkillVisibility` 也存在相同结构（`session.zig:1079-1101`）：内存覆盖与 session_info 追加分属两个临界区，多个连接可让重开后的技能可见性与实时状态不同。

**建议**

在根会话状态锁内按既定锁顺序追加对应 session_info，并在写成功后改变权威内存状态。随后释放锁，再更新派生 index 和广播。不要额外维护一套同步版本号。增加受控交错的双连接模式变更/重开测试。

## P2

### B-05：可移植导出遗漏 custom message，复制和导出的上下文不同

**严重度：P2；置信度：高；证据类型：代码路径证明。**

**位置**

- `zig/engine/session/custom.zig:130-142`：custom message 仅提交 `session.custom_message` 事件；它也是模型历史的来源，不另写 `.item`。
- `zig/engine/session/archive.zig:52-59`、`81-84`：可移植事件白名单不包含该事件；只有本地 fork 特判保留。
- `zig/engine/session/actions.zig:105-114`、`134-136`：transcript、copy all 和 export 走普通 `capture`，而不是 `captureFork`。

**影响**

通过 RPC/扩展添加的用户级 custom 内容能够影响模型，且重开后会恢复（`custom.zig:47-55`），但 `/copy all`、transcript 和 JSONL/Markdown 导出都没有这部分内容。导出再导入后的上下文也与本地 fork 不同。

这与图片变量等运行态不转移不同：丢失的是已持久化并进入模型的文本。若产品确实希望排除某些内部 custom 类型，应按类型或 display 语义明确筛选，不能统一删掉普通扩展消息。

**建议**

定义普通 custom message 的归档表示；至少把可移植的用户级内容转为受控 item，并按显示属性决定 transcript 呈现。为普通 custom 文本增加 capture/export/import 测试。现有 `tests/custom_worker.test.ts` 覆盖重启及输入注入，没有覆盖导出。

## P3

未单列清理项。观察到根 `README.md:27` 仍写 `Session.file_mutex`，实际已是 `Session.event_log.mutex`（`session.zig:74`、`106-107`）。这是文档符号过时，不影响当前锁机制；可随文档维护更正。

## 待确认

- **已批准但尚未消费的请求能否跨权限切换继续执行。** `approval_gate.zig:106-107` 在 setMode 中跳过已有 decision 的 pending；`298-304` 消费 allow 时不再检查模式。允许的交错是“批准 → 切 plan → waiter 消费”。`kernel/tools.zig:100-103` 只再次检查 cancel，随后 `449-465` 可写文件。若产品约定切换模式应撤销所有尚未执行的请求，这需要修正；本报告不把该语义争议计入已确认项。
- **内核快照切换失败的提示可能与实际状态不同。** `rewind.zig:676-683` 的 rename/delete 错误被吞掉；rename 失败可能保留旧 kernel-state，但返回 `has_snapshot=false`。未做权限故障注入，需验证 worker 随后究竟读到何种状态。建议和 B-02 一起检查，不把“目标文件存在”误当成“切换成功”。
- **Journal.add 的 OOM 路径可能双重释放。** `journal.zig:388-389` 在 ingest 中为 node 设置 errdefer，而 `437` 调用的 add 也在 `179-180` 声明失败时释放同一 node。带 sha/label 的条目在 ArrayList/HashMap 分配失败时可能两次 free。未用失败分配器实测，且依赖 OOM，不计入高优先级发现。

## 已检查清单

### 完整阅读

- `AGENTS.md`
- `README.md`
- `zig/engine/session/README.md`
- `zig/engine/session/actions.zig`
- `zig/engine/session/approval_gate.zig`
- `zig/engine/session/archive.zig`
- `zig/engine/session/auto_refine.zig`
- `zig/engine/session/context_window.zig`
- `zig/engine/session/custom.zig`
- `zig/engine/session/deletion.zig`
- `zig/engine/session/event_log.zig`
- `zig/engine/session/image_replay.zig`
- `zig/engine/session/journal.zig`
- `zig/engine/session/kernel.zig`
- `zig/engine/session/manager.zig`
- `zig/engine/session/messages.zig`
- `zig/engine/session/questions.zig`
- `zig/engine/session/rewind.zig`
- `zig/engine/session/scheduler.zig`
- `zig/engine/session/selectors.zig`
- `zig/engine/session/session.zig`
- `zig/engine/session/session_components_test.zig`
- `zig/engine/session/session_file.zig`
- `zig/engine/session/shadow_git.zig`
- `zig/engine/session/spans.zig`
- `zig/engine/session/steering_queue.zig`
- `zig/engine/session/store.zig`
- `zig/engine/session/task_control.zig`
- `zig/engine/session/tree.zig`
- `zig/engine/session/tree_entries.zig`
- `zig/engine/session/turn_controller.zig`
- `zig/engine/session/usage.zig`
- `zig/engine/agent/branch_summary.zig`
- `zig/daemon/branch_summary.zig`
- `tests/session_actions.test.ts`
- `tests/session_recovery.test.ts`
- `tests/rewind_workspace.test.ts`
- `tests/custom_worker.test.ts`

### 按调用点或相关段落核对

- `zig/daemon/dispatch_sessions.zig`：rename、undo/redo 与异步任务入口。
- `zig/daemon/dispatch_turns.zig`：approval.resolve、mode.set。
- `zig/engine/agent/compaction.zig`：保留尾部与 compaction 提交。
- `zig/engine/agent/steering.zig`：队列 checkpoint 的 arena 生命周期和 announcing 释放。
- `zig/engine/agent/loop.zig`：历史 item、执行 ID 和宿主调用入口。
- `zig/engine/agent/model_io.zig`：消息编码调用点。
- `zig/engine/kernel/bridge.zig`：stopDiscard 与内核停止顺序。
- `zig/engine/kernel/tools.zig`：审批后的取消检查和文件写入。
- `zig/clients/tui/state/state_timeline.zig`：工具执行 ID 的匹配和重放。
- `docs/persistence-design.md`：journal、快照、undo/redo 与 pending 契约。
- `docs/branch-switching.md`：切分支不恢复文件/内核、检查点保留窗口。
- `docs/session-import.md`：导入后模型上下文和可移植性。
- `docs/tree-browser.md`：树导航与标签行为。

### 已排除的误报

- `archive.zig`、`session_file.zig` 等多处没有逐项 free：调用约定使用操作 arena，不按一般 allocator 泄漏上报。
- `steering_queue.zig:141-151` 的 checkpoint 临时分配由 `agent/steering.zig:15-20` 的 arena 统一释放。
- Session 删除不会因“不 busy”就销毁已加载对象：`manager.zig:69-79` 对任何已加载根或子会话返回 `ActiveSession`；裸 Session 指针留到 shutdown。auto_refine 与 shutdown 的等待顺序交给 runtime 区域评审。
- `tree.navigateWithSummary` 明确只移动对话，不恢复工作区和 Python；代码与分支切换文档一致。
