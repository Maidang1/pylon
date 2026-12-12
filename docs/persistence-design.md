# pylon 持久化设计

> 存储结构直接参考 prime-agent（PrimeIntellect-ai/prime-agent，commit `32f83ed`）：每个会话一个树形、只追加的 JSONL 文件，内核快照放在会话的 artifacts 目录、按变量序列化。在此之上补齐 prime-agent 没有的两块：每轮开始时的内核快照和 shadow git 文件快照，让撤销能同时回退对话、内核与文件。
>
> 仍在原型阶段：格式直接覆盖，不做版本号与旧数据迁移。

---

## 1. 目标与范围

### 必须支持的场景

| 场景 | 用户期望 |
|---|---|
| **撤销 / 重做** | 把会话退回到某一轮开始之前：对话、UI 时间线、Python 变量、工作区文件一起回去；后悔了还能再回来 |
| **内核 revive** | Python 内核崩溃、daemon 重启后，变量自动恢复，模型能继续用 |
| **元数据检索** | 按标题、首条 prompt、工作区、时间找到并恢复一个会话 |

### 明确不做

* 会话内容全文检索（需要时现场 grep 或后续引入 FTS）。
* 外部副作用的回滚（网络请求、`git push`、数据库写入）。
* workspace 之外文件的回滚（只告知，不恢复）。
* 任意分支的可视化浏览与 fork；文件本身是树，但只提供线性撤销 + 重做。

---

## 2. 参考：prime-agent 的做法

| 方面 | prime-agent | pylon |
|---|---|---|
| 会话文件 | `sessions/<id>.jsonl`，首行 header，之后每行一个带 `id` / `parentId` 的 entry，构成一棵树 | 相同；UI 事件与模型上下文合并在这一个文件里 |
| 当前位置 | leaf = 文件最后一条 entry；回到旧节点 = 下一条 entry 挂到旧节点下，旧分支原样保留 | 相同 |
| 压缩 | 追加 `compaction` entry，不改写文件 | 相同 |
| 写入 | 只追加；首次落盘用临时文件 + fsync + rename；首条 assistant 之前不落盘 | 只追加；首个 turn 开始时才创建文件 |
| 内核快照 | `session-artifacts/<id>/kernel-state.dill` + `.json`，只有最新一份，按变量记录，dill | 相同，另外在每轮开始时保留一份，供撤销使用 |
| 回到旧节点时的内核 | 不动（"the kernel stays warm"） | 恢复到目标 turn 开始时的快照 |
| 文件回滚 | 无 | shadow git |
| 子会话 | `session-artifacts/<parent>/<child>/` | 子会话文件放在父会话的 artifacts 目录下 |

---

## 3. 状态清单与真相源

| 状态 | 真相源 | 撤销时 |
|---|---|---|
| 模型上下文 | 会话文件中，当前路径上的 `item`、`compaction`、`undo` / `redo` entry | 移动 leaf |
| UI 时间线 | 当前路径上的 `event` entry | 移动 leaf |
| 会话元数据 | header 与 `session_info` entry（按文件顺序取最后的值） | 不变 |
| token 用量 | 全文件的 `usage` entry 之和 | 不变（花掉的 token 不会退回） |
| Python 内核 | 进程内存；快照文件 | 用目标 turn 开始时的快照重启 |
| 工作区文件 | 磁盘；shadow git commit | 按 diff 恢复 |

**基本原则：日志负责"发生了什么"，快照负责"能回到哪里"。** LLM 输出不确定、工具有副作用，所以永远不靠重放代码恢复状态。

---

## 4. 不变量

1. **原子单元是 turn。** 一次撤销把对话、时间线、内核、文件一起移到目标 turn 开始之前；某一部分做不到时必须在结果里报告，不能静默。
2. **模型的信念与世界一致。** 每次撤销、重做或 revive 后，模型上下文里都有一条说明：状态来自哪一轮、哪些变量未恢复、哪些副作用撤不回。
3. **会话文件只追加。** 撤销、重做、压缩都是追加一条 entry；除了截掉崩溃留下的半行，任何操作都不改写已写入的字节。
4. **撤销可重做，语义与编辑器一致。** 连续撤销后可以逐步重做；新的 turn 让重做不可用。
5. **派生物可删。** `index.json`、内核快照、shadow git 丢失或损坏时，会话照常加载，只是能力降级。
6. **成本有上限。** 内核快照的份数与体积、shadow git 首次快照规模都有阈值；turn 结束不因快照阻塞。

---

## 5. 会话文件

### 5.1 位置与生命周期

* 根会话：`sessions/<session_id>.jsonl`。会话列表只扫描这个目录，不需要再按 `parent_id` 过滤。
* RLM 子会话：`session-artifacts/<parent_id>/rlm/<child_id>.jsonl`。孙会话同理放在 `session-artifacts/<child_id>/rlm/` 下。子会话不建 turn、不做内核快照。
* **惰性创建**：会话创建时只存在于内存，首个 turn 开始时才写出 header 和第一条 entry。`/clear` 反复新建会话不会留下空文件。
* 文件 `0600`，目录 `0700`。

### 5.2 行格式

第一行是 header：

```jsonc
{"type":"session","id":"sess-19a7c3e2b10","created_at_ms":1764162100000,
 "workspace":"/Users/me/proj","parent_id":null,"rlm_depth":0}
```

之后每行一个 entry，公共字段：

| 字段 | 含义 |
|---|---|
| `id` | 整数，取自会话的 seq 计数器，单调递增、永不复用（见 5.3） |
| `parent_id` | 父 entry 的 id；第一条 entry 为 `null` |
| `ts_ms` | 写入时间 |

entry 类型：

| `type` | 其余字段 | 进入模型上下文 | 进入 UI 重放 |
|---|---|---|---|
| `item` | `item`：一个 Responses API input item | 是 | 否 |
| `event` | `event`：UI 帧类型；`payload`：帧内容 | 否 | 是 |
| `turn` | `op`（`prompt` / `shell`）、`label`、`files`、`kernel`，见 7.1 | 否 | 作为 `/rewind` 的候选点 |
| `compaction` | `summary` | 以摘要替换此前的全部内容 | 作为 `compact.summary` |
| `undo` | `target`、`from_leaf`、`files_from`、`restore_files`、`notice`，见 7.2 | `notice` 作为一条消息 | 作为 `system.notice` |
| `redo` | `undo`、`notice`，见 7.3 | 同上 | 同上 |
| `session_info` | `title?`、`title_auto?`、`first_prompt?`、`mode?`（只写变化的字段） | 否 | 否 |
| `usage` | `input_tokens`、`output_tokens` | 否 | 否 |

示例：

```jsonc
{"type":"turn","id":41,"parent_id":40,"ts_ms":…,"op":"prompt","label":"把失败记录导出到 gen/out.txt","files":"3f2a9c…","kernel":true}
{"type":"event","id":42,"parent_id":41,"ts_ms":…,"event":"user.message","payload":{"text":"把失败记录导出到 gen/out.txt"}}
{"type":"item","id":43,"parent_id":42,"ts_ms":…,"item":{"type":"message","role":"user","content":[…]}}
```

现有的持久化事件（`emit(..., persist = true)`）全部变成 `event` entry；不落盘的增量帧（`llm.text_delta`、`ptc.stdout_delta` 等）照旧只广播。`session.cleared` 随 `/clear` 改为新建会话而删除。

### 5.3 id、seq 与 leaf

* **id 就是 seq。** 落盘的 entry 用它分配到的 seq 作为 id；不落盘的增量帧同样消耗 seq，所以 id 不连续。加载时从文件尾部向前读到完整的最后一行，取其 `id` 作为 seq 起点，不扫描整个文件。
* **leaf = 文件最后一条 entry**（同 prime-agent）。新 entry 的 `parent_id` 总是当前 leaf。
* **路径** = 从 leaf 沿 `parent_id` 回到第一条 entry。父节点总比子节点先写入，所以路径上的 entry 在文件里按 id 升序排列：顺序读文件、只保留路径上的 id，就得到有序路径。
* **加载**：流式读一遍文件，内存里只保留 `id → (parent_id, type, 文件偏移)` 的索引，以及当前路径上的上下文 item。客户端 attach 时，按偏移回读路径上的 `event` entry 重放。

### 5.4 拼模型上下文

沿路径从前往后：

* `item` → 加入；
* `compaction` → 丢弃之前收集的全部内容，换成一条摘要消息（`[Summary of the earlier conversation]\n…`）；
* `undo` / `redo` → `notice` 作为一条消息加入；
* 其余跳过。

撤销跨过压缩时，那条 `compaction` entry 已不在路径上，自然拿回压缩前的上下文。自动压缩阈值 `AUTO_COMPACT_BYTES` 按拼出来的上下文大小计算。`Session.replaceHistory` 与 `SessionStore.rewrite` 不再需要。

### 5.5 写入与修复

* 每条 entry 一次 `write`，不 fsync（与 prime-agent 相同）。daemon 崩溃最多丢正在写的那一行。
* 加载时最后一行不完整或不是合法 JSON → 截掉。这是唯一会改写会话文件的情况。
* 中间某行非法 → 跳过并记录日志；父节点缺失的 entry 当作挂在其前一条合法 entry 之下。

---

## 6. 内核快照（参考 prime-agent）

### 6.1 文件

```text
session-artifacts/<session_id>/
├── kernel-state.dill          # 最新快照，revive 读它
├── kernel-state.json          # 最新快照的清单
└── kernel/
    ├── <entry_id>.dill        # turn 开始时、撤销前保留的快照
    └── <entry_id>.json
```

### 6.2 格式

* **payload**：magic 头，后接每个变量一条记录：`u32 名字长度 · 名字 · u64 blob 长度 · dill blob`。每个变量只序列化一次，流式写入。
* **序列化器**：dill，`dill.settings["recurse"] = True`。dill 由 daemon 提供的 Python 环境安装；缺失时快照关闭，并提示一次。
* **逐变量，失败只跳过自己**：序列化失败、超过上限的变量记入清单的 `skipped`，不影响其他变量。名字以 `_` 开头的变量和 SDK 注入的对象（`sh`、`edit` 等）不参与。
* **上限**：单变量 16MB，单次快照 256MB（与 prime-agent 相同）。记录头先计入总量，写完的记录永远不会超出上限。
* **清单**（`kernel-state.json`）：

  ```jsonc
  {
    "saved_names": ["cfg", "df"],
    "skipped": [{ "name": "sock", "reason": "TypeError: cannot pickle 'socket' object" }],
    "bytes": 18432,
    "python_version": "3.12.7",
    "ts_ms": 1764162100000
  }
  ```

* **原子性**：payload 与清单各写一个同目录临时文件，两个都写完后才依次 `os.replace`。任何一步失败都保留上一对完整的 payload 和清单。
* **已知限制**：变量之间的共享引用不保留（`b = a` 恢复后是两个对象）；socket、线程、CUDA 上下文等对象无法恢复。

### 6.3 何时拍

* **turn 结束**，且本轮执行过 Python（Zig 侧 `kernel_dirty`，`exec` 时置位）：异步发 `snapshot_state`，写到 `kernel-state.*`，不阻塞 `s.end()`。Python 命令队列是串行的，下一次 `exec` 自然排在快照之后。
* **内核正常停止前**（daemon 退出等）：若 `kernel_dirty`，同步补拍一次，带超时（参考 prime-agent 的 dispose flush）。
* **turn 开始**：先等在途快照完成，再把 `kernel-state.*` 硬链接为 `kernel/<turn_id>.*`。Python 用 `os.replace` 写新文件，旧 inode 不受影响，所以硬链接不复制数据。`kernel-state.*` 不存在时 `turn.kernel = false`。
* **撤销前**：若 `kernel_dirty` 先同步补拍，再把 `kernel-state.*` 硬链接为 `kernel/<undo_id>.*`，供重做使用。

### 6.4 revive

* `PtcBridge.ensureStarted` 拉起进程、收到 `ready` 后，若是根会话且 `kernel-state.dill` 存在，先发 `restore_state`，再执行用户代码。
* **恢复时不重新打开文件**：dill 默认会用保存时的 mode 重新打开文件句柄，`"w"` 会清空用户文件。参考 prime-agent 的 `GuardedUnpickler`，把文件句柄恢复成占位对象。
* 每次 revive 都向上下文注入说明（不变量 2），例如：*"Python 内核已重启，并恢复到最近一次快照：已恢复 df, cfg；未恢复 sock (socket)。快照之后执行的代码效果已丢失。"*
* `ptc.kernel_started` 增加字段 `revived`、`restored`、`skipped`。
* `restore_state` 本身导致崩溃（例如反序列化大对象 OOM）：同一快照连续失败 2 次后放弃，以空内核启动并告知。

### 6.5 安全

dill 反序列化等价于执行代码。`~/.pylon` 与会话目录 `0700`，快照文件 `0600`；快照路径只由 daemon 根据已校验的 `session_id` 拼出，不接受客户端传入，也不暴露给任何外部 RPC。

---

## 7. 撤销与重做

### 7.1 turn entry

* 只有用户发起、会改变会话或工作区状态的操作才算 turn：`prompt.submit`（含 `!<python>`）和 `shell.exec`（`!cmd`）。`/compact` 与 `/clear` 不是 turn。
* turn 开始前追加一条 `turn` entry，本轮的其余 entry 都是它的后代。字段：
  * `files`：此刻 workspace 的 shadow git commit（第 8 节）；git 不可用时为 `null`；
  * `kernel`：是否保留了 `kernel/<turn_id>.*`。
* 本轮 SDK 写过的 workspace 外路径，在写入时追加为 `event` entry（`files.uncovered`）。撤销时汇总被撤销那段路径上的这些 entry，在结果和说明里列出，仅用于告知。
* turn 开始前的状态包含两轮之间用户的手动改动，所以撤销不会抹掉它们。

### 7.2 撤销：`undo(T)`

`/undo` 时 T 是路径上最近的 `turn`；`/rewind` 时 T 是路径上的任一 `turn`，一次撤销多轮。

前置条件：`s.tryBegin()` 成功；当前根会话树下没有运行中的后台任务（否则返回错误，请求带 `kill_bg: true` 时先级联终止）。

1. **保存现场**：预先分配 `undo` entry 的 id U；shadow git 快照得到 commit C；内核按 6.3 补拍并保留为 `kernel/<U>.*`。
2. **写意图**：原子写 `session-artifacts/<id>/pending.json`（`{ entry: U, op: "undo", … }`），见 7.4。
3. **提交**：追加 `undo` entry U：`parent_id = T.parent_id`，`target = T.id`，`from_leaf` = 撤销前的 leaf，`files_from = C`，`restore_files`，`notice`。U 成为 leaf。
4. **恢复**：
   * 文件：若 `restore_files`，按 `diff(T.files, C)` 恢复（8.3）；
   * 内核：`s.kernel.stop()`；用 `kernel/<T>.*` 覆盖 `kernel-state.*`（T 没有快照时删除）。下次执行时惰性启动并 revive。
5. **收尾**：删除 `pending.json`；按新路径重建上下文；向所有 attach 的客户端重放（`session.attached` → 路径上的 events → `session.snapshot`），再发 `session.restore_result`。

### 7.3 重做

从 leaf 往上跳过 `redo` entry；若遇到 `undo` entry U，则可以重做到 `U.from_leaf`，否则重做不可用。重做栈因此不需要单独存储。

1. 写意图（同 7.2 第 2 步）。
2. 追加 `redo` entry R：`parent_id = U.from_leaf`，`undo = U.id`，`notice`。R 成为 leaf。
3. 文件：若 `U.restore_files`，按 `diff(T.files, U.files_from)` 恢复到 `U.files_from`（T = `U.target`）；内核：`s.kernel.stop()`，用 `kernel/<U>.*` 覆盖 `kernel-state.*`。
4. 收尾同 7.2 第 5 步。重做不保存现场。

示例（L 为第 2 轮结束时的 leaf）：

| 操作 | 追加的 entry | 新 leaf 的状态 | 之后能否重做 |
|---|---|---|---|
| `/undo` | U1：挂在 T2 之前，`from_leaf = L` | 第 2 轮之前 | 能，回到 L |
| `/undo` | U2：挂在 T1 之前，`from_leaf = U1` | 第 1 轮之前 | 能，回到 U1 |
| `/redo` | R1：挂在 U1 下 | 第 2 轮之前 | 能（跳过 R1 遇到 U1），回到 L |
| `/redo` | R2：挂在 L 下 | 第 2 轮结束 | 不能 |
| 在 U1 之后发新 prompt | T3：挂在 U1 下 | 新的第 2 轮 | 不能 |

已知限制：撤销之后、重做之前，若用户手改了本次 diff 范围内的文件，重做会覆盖这些手改；diff 范围外的文件不受影响。

### 7.4 崩溃恢复

`pending.json` 记录正在进行的撤销或重做。加载会话时若它存在：

* leaf 不是 `pending.entry`（第 3 步之前崩溃）→ 什么都没提交，删除 `pending.json`；
* leaf 是 `pending.entry` 时，先捕获当前工作区，把原定的文件变更合并到当前树。已恢复的路径保持原样，未完成的路径继续恢复。若离线编辑发生冲突或恢复失败，保留 `pending.json` 并通知用户和模型。解决冲突后，可在新回合开始前重启 daemon 并重新打开会话以重试。内核快照按已提交的会话位置恢复。

### 7.5 保留与清理

* 内核快照：保留当前路径上最近 20 个 turn 的 `kernel/<turn_id>.*`，以及重做链上 `undo` entry 的快照，总量不超过 2GB，超出时从最旧的删起。更早的 turn 仍可撤销对话和文件，内核不恢复，并在说明里注明。
* shadow git ref：保留当前路径上最近 50 个 turn、重做链上的 `undo` 及其 `target` turn（重做要用它做 diff）对应的 ref，其余删除，gc 规则见 8.4。ref 已删除的 turn 在 `/rewind` 列表里 `has_files = false`，撤销到它时只恢复对话和内核，并在结果里注明文件未恢复。
* 会话文件里被放弃的分支不删除（只追加）。体积影响见待验证 3。

---

## 8. 文件：shadow git

### 8.1 仓库与隔离

* 每个 workspace 一个仓库：`~/.pylon/shadow/<sha256(workspace 绝对路径)[0..16]>.git`（bare，`0700`），目录里放一个 `pylon-workspace` 文件记录 workspace 路径，便于排查和清理孤儿仓库。同一 workspace 的多个会话共享对象库，天然跨会话去重。
* 每个会话一个独立 index：`GIT_INDEX_FILE=<shadow>.git/index-<session_id>`，避免并发会话争用 `index.lock`。
* 每条 git 命令都显式隔离用户环境：

  ```
  GIT_DIR=<shadow>.git  GIT_WORK_TREE=<workspace>  GIT_INDEX_FILE=…
  GIT_CONFIG_NOSYSTEM=1  GIT_CONFIG_GLOBAL=/dev/null  GIT_TERMINAL_PROMPT=0
  git -c core.autocrlf=false -c core.hooksPath=/dev/null …
  ```

  永远不读写用户仓库的 `.git/`、HEAD、index 或 config。workspace 内的 `.gitignore` 照常生效；`.git` 目录本身 git 永远不会收录。

### 8.2 快照

只用 plumbing 命令，不动 HEAD，也不触发 hooks：

```
git add -A                                   # 进入会话自己的 index
tree=$(git write-tree)
commit=$(git commit-tree $tree -m "pylon <session_id> <entry_id>")
git update-ref refs/pylon/<session_id>/<entry_id> $commit
```

* 触发时机：每个 `turn` entry 写入前、每次撤销保存现场时。
* tree 与上一个 commit 相同时复用它，不新建。
* commit 不带父节点：每个快照只靠自己的 ref 可达，删掉 ref 后 gc 才能真正回收（带 `-p` 时最新的 ref 会让整条链永远可达）。
* workspace 外的 SDK 写入：`tools.zig` 的 `writeFile` / `editReplace` 在 `rp.inside == false` 时追加 `files.uncovered` 事件（7.1），仅用于告知。

### 8.3 恢复

默认的文件撤销只处理能够归属于所选回合的写入。其他编辑器、终端或会话在同一工作区创建的文件会保留。缺少写入归属记录的历史回合也使用这个默认值。

SDK 文件工具直接记录写入前后的内容。Python 内核在同一个单元格内观察普通文件的写入和关闭；关闭时若文件已被编辑器原子替换，会保留该路径。如果另一个进程在句柄关闭前原地写入同一文件，关闭时读取的内容可能混合两者的写入。跨单元格保持打开的句柄和子进程写入可通过完整回合快照恢复。

在 `/rewind` 面板按 `f` 可切换文件恢复范围：已记录的 Agent 写入、关闭、回合内的全部变更。全部变更包含同一时间段内用户自己的编辑，适合在确认文件范围后恢复普通 shell 或子进程造成的变更。

撤销会把所选回合的逆向变更合并到当前工作区。遇到与回合结束之后的编辑冲突时，在写回之前停止。重做应用该次撤销实际保存的变更；解决冲突后可以重试。

### 8.4 保护与限制

| 情况 | 处理 |
|---|---|
| 未安装 git | daemon 启动时探测 `git --version`。缺失时文件快照关闭（`files = null`），TUI 显示一次性提示"安装 git 以启用文件撤销"；撤销仍会恢复对话和内核，并在结果里说明文件未恢复 |
| 首次快照规模过大 | 首次快照前用 `git ls-files --others --exclude-standard -z` 统计未忽略的文件数与体积；超过阈值（默认 20,000 个文件或 1GB）时对该 workspace 关闭文件快照并提示用户补 `.gitignore` |
| 单个大文件 | 首次扫描时超过 50 MiB 的文件写入影子仓库的 `info/exclude`。后续新增或变大的超限文件跳过本次暂存，已跟踪文件保留上一次的索引版本。恢复操作若会覆盖或删除磁盘上的超限文件，会在写回前停止 |
| 嵌套 git 仓库 / submodule | git 只会记录 gitlink，不记录其内容；在文档与提示中说明 |
| ref 清理与 GC | 每个 turn 开始时按 7.5 删除本会话不再保留的 ref；删掉过 ref 时跑 `git gc --auto --prune=1.hour.ago`：松散对象攒够才真正打包、后台运行，不阻塞 turn。绝不 `--prune=now`，防止删掉其他会话刚写入、尚未建 ref 的对象；并发由 git 自己的 `gc.pid` 锁保证同时只跑一个 gc |
| 用户的 `.gitignore` 忽略了被 agent 修改的文件 | 若恢复将新增同名路径，而磁盘已有未纳入快照的文件，恢复会在写回前停止 |

---

## 9. 元数据与检索

### 9.1 元数据

没有单独的元数据文件，会话元数据来自会话文件本身：

| 字段 | 来源 |
|---|---|
| `id`、`workspace`、`parent_id`、`created_at_ms` | header |
| `title`、`title_auto`、`first_prompt`、`mode` | `session_info` entry，按文件顺序取每个字段最后一次出现的值；不随撤销变化 |
| `turn_count` | 当前路径上的 `turn` entry 数 |
| `input_tokens` / `output_tokens` | 全文件 `usage` entry 之和 |
| `updated_at_ms` | 最后一条 entry 的 `ts_ms` |

**自动标题**：新会话标题为空且 `title_auto = true`；首条 prompt 提交时追加 `session_info { title: prompt 第一行前 60 字符, first_prompt: 前 200 字符 }`。用户显式改名时追加 `title_auto: false`，之后不再自动覆盖。

### 9.2 sessions/index.json

* 内容：所有根会话的 `id、title、workspace、first_prompt、mode、turn_count、created_at_ms、updated_at_ms`。
* daemon 持有内存副本，由 store 级互斥锁保护；会话创建、追加 `session_info` 或 `turn` 时更新内存副本并原子写回（防抖）。
* 文件不存在或解析失败时，扫描 `sessions/*.jsonl` 重建。
* `SessionManager.latest` 与 `listJson` 改为读索引。

### 9.3 查询

* `session.list` 增加参数：`{ query?: string, scope?: "workspace" | "all" }`。默认 `scope = "workspace"`，只列出当前 daemon workspace 的会话。
* `query`：对 `title`、`first_prompt`、`workspace` 做不区分大小写的子串匹配，空格分隔的多个词需同时命中。在 daemon 内完成，结果按 `updated_at_ms` 倒序。
* 返回项增加 `workspace`、`first_prompt`、`turn_count`、`created_at_ms`。
* TUI `SessionsModal` 顶部增加过滤输入框（防抖后重新请求），`Tab` 切换 workspace / all。

### 9.4 `/compact` 与 `/clear`

* **`/compact`（手动或自动）**：追加一条 `compaction` entry，不改写文件，不算 turn。撤销到压缩之前的 turn 时自然拿回压缩前的上下文；不提供"撤销 compact"这一操作。
* **`/clear`**：新建一个空白会话并附着，与原 `/reset` 合并（`/reset` 保留为别名）。旧会话文件、内核快照、shadow git ref 原样保留，可在会话列表中检索并重新附着，附着后仍可撤销、内核仍可 revive。daemon 侧移除 `session.clear` 命令与 `Session.clear`。这改变了 `docs/DESIGN.md` 中"clear 保留 Python 变量"的约定，实现时同步更新该文档。

---

## 10. 协议与 TUI

### 10.1 新增与变更的帧

| 方向 | `type` | payload |
|---|---|---|
| TUI → daemon | `turn.list` | `{}` |
| daemon → TUI | `turn.list_result` | `{ leaf, redo_available, items: [{ id, op, label, ts_ms, has_files, has_kernel }] }`，items 为当前路径上的 `turn`（新到旧） |
| TUI → daemon | `session.undo` | `{ turn_id?, restore_files?: true, include_unattributed?: false, kill_bg?: false }`，`turn_id` 缺省为路径上最近的 turn |
| TUI → daemon | `session.redo` | `{ kill_bg?: false }` |
| daemon → TUI | `session.restore_result` | `{ op: "undo" \| "redo", entry_id, turn_id, redo_available, files: { restored, deleted, uncovered, disabled_reason? }, kernel: { reset: true, has_snapshot }, notes: [] }` |
| TUI → daemon | `session.list` | 增加 `query`、`scope` |
| daemon → TUI | `ptc.kernel_started` | 增加 `revived`、`restored`、`skipped` |
| daemon → TUI | `system.notice` | git 缺失、workspace 过大等一次性提示 |

`restore_files: false` 时只恢复对话、时间线和内核，结果里注明文件未动。

### 10.2 斜杠命令

* `/undo`：撤销路径上最近的 turn；没有 turn 时提示不可用。
* `/redo`：按 7.3 重做；不可用时提示。
* `/clear`（别名 `/reset`）：新建空白会话并附着，旧会话保留。
* `/rewind`：打开 `RewindModal`，列出路径上的 turn（label、时间、是否含文件和内核快照），`[f]` 切换是否恢复文件，`Enter` 执行。

### 10.3 Python worker 帧

| 方向 | `type` | payload |
|---|---|---|
| daemon → worker | `snapshot_state` | `{ id, path, manifest_path, max_bytes, max_variable_bytes }` |
| daemon → worker | `restore_state` | `{ id, path }` |
| worker → daemon | 对应的 `done` | `{ saved_names, skipped, bytes }` / `{ restored, failed }` |

---

## 11. 存储布局

```text
~/.pylon/                                     # 0700，PYLON_HOME 可覆盖
├── config.json
├── pylond.sock · pylond.sock.pid
├── pylond.lock                               # flock：同一 home 只允许一个 daemon
├── sessions/
│   ├── index.json                            # 根会话索引，可重建（0600）
│   └── <session_id>.jsonl                    # 根会话文件：树形，只追加（0600）
├── session-artifacts/
│   └── <session_id>/                         # 0700
│       ├── kernel-state.dill · .json         # 最新内核快照（revive）
│       ├── kernel/<entry_id>.dill · .json    # turn 开始时 / 撤销前的快照（撤销、重做）
│       ├── pending.json                      # 进行中的撤销或重做，完成后删除
│       └── rlm/<child_id>.jsonl              # RLM 子会话文件
└── shadow/
    └── <ws_hash>.git/                        # 每个 workspace 一个 bare 仓库（0700）
        ├── pylon-workspace                   # workspace 绝对路径
        ├── index-<session_id>
        ├── info/exclude
        └── refs/pylon/<session_id>/<entry_id>
```

旧格式的会话目录（`sessions/<id>/`）不再读取，原型阶段直接覆盖。

`pylond.lock`：现在用 `PYLON_SOCK` 或 `--socket` 可以在同一 home 下起第二个 daemon，两个进程会同时追加同一个会话文件、写同一个 `index.json`。daemon 启动时对它加 flock，拿不到锁就退出。

---

## 12. 落地路线

| 阶段 | 内容 | 主要改动 | 验证 |
|---|---|---|---|
| **P1 会话文件** | 树形 JSONL、合并 events 与 history、`session_info` / `usage`、惰性创建、尾行修复、`index.json` 与查询、`/clear` 改为新建会话 | `zig/engine/session/store.zig`、`session.zig`、`manager.zig`、`zig/engine/agent/loop.zig`（上下文拼装、压缩改为追加）、`zig/daemon/server.zig`、`src/index.tsx`、`src/components/SessionsModal.tsx`、`docs/DESIGN.md` | 上下文与 UI 重放正确；尾行截断；seq 尾读正确；压缩后重启上下文正确；查询过滤；`/clear` 后旧会话可重新附着 |
| **P2 内核快照与 revive** | prime 式逐变量快照、脏标记、异步快照与停止前补拍、`GuardedUnpickler`、revive 与告知 | `python/ptc_worker/runtime.py`、`rpc.py`、`zig/engine/kernel/bridge.zig`、`zig/engine/agent/loop.zig`、`src/index.tsx` | 不可序列化变量只跳过自己；上限生效；REPL 里定义的函数与类能恢复；恢复不清空用户文件；`SIGKILL` 与 daemon 重启后变量仍可用 |
| **P3 撤销与重做** | `turn` entry、每轮内核快照的硬链接、shadow git、`undo` / `redo`、`pending.json`、`/undo` `/redo` `/rewind`、保留与清理 | 新增 `zig/engine/session/shadow_git.zig`；`session.zig`、`zig/engine/kernel/tools.zig`（`files.uncovered`）、`server.zig`、`src/client/protocol.ts`、新增 `src/components/RewindModal.tsx` | 跨压缩撤销拿回原上下文；`sh.run` 与 Python `open()` 改的文件能恢复；新建文件被删除；7.3 示例表逐行成立；提交后崩溃能前滚；多会话共享 workspace 互不误伤；git 缺失时降级与提示 |

P3 不拆成"先对话后文件"两步发布：只回退对话不回退文件，会让模型的认知与磁盘状态不一致，违背不变量 2。

---

## 13. 待验证

1. **dill `recurse = True` 对 `__name__ = "__ptc__"` 下函数与类的处理**：能否按值序列化并在新内核里恢复。prime-agent 依赖同样的设置，但它的命名空间约定可能不同，需要测试确认。
2. **turn 开始前 `git add -A` 的耗时**：在中大型仓库（10k–50k 文件）上测量；若明显影响首 token 延迟，考虑与模型请求并行执行（快照必须在第一个工具调用之前完成）。
3. **被放弃分支对文件体积的影响**：频繁撤销的长会话里，会话文件会保留所有分支。观察实际体积，必要时再提供"导出当前路径为新会话"的压实操作。
4. **每轮内核快照的磁盘占用**：逐变量格式没有跨快照去重，变量没变的轮次也会存一份完整 payload（硬链接只在本轮没执行 Python 时省空间）。观察实际体积，再调整 7.5 的保留份数与总量上限。
