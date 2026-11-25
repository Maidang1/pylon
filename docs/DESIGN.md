# zig-agent 核心设计文档

> **定位**：基于 **OpenTUI (`@opentui/react`) + Zig (`0.16.0`)** 构建的终端编程 Agent，融合 **Claude Code 风格的 TUI 交互体验** 与 **Prime-Agent 持久化 PTC-First（Programmatic Tool Calling）架构**。

---

## 1. 设计目标与核心原则

1. **PTC-First（代码即工具编排）**：
   - 模型主工具收敛为单一持久化 `python_repl`，避免多轮 JSON Tool Call 往返延迟。
   - Python 3.12 常驻异步内核跨轮次保留变量、AST 索引、中间分析结果与函数状态。
   - 文件读写、搜索、编辑、Shell 执行与递归子 Agent 均通过预导入 Host SDK（`fs`、`edit`、`search`、`sh`、`rlm`、`harness`）经由 Zig 宿主拦截执行。
2. **Claude Code 级 TUI 体验**：
   - 使用 `@opentui/react@0.9.9`（Bun TSX）直接映射到原生终端渲染原语：`<box>`、`<scrollbox>`、`<code>`、`<diff>`、`<markdown>`、`<textarea>`、`<select>`。
   - 所有破坏性或写操作（`edit.*`、`sh.run`）在宿主侧挂起，TUI 内联渲染 `<diff view="unified" | "split">` 并支持 `y`（单次允许）/ `a`（本会话自动允许）/ `n`（拒绝并附带反馈）。
3. **Daemon 持久化（`zig-agentd`）**：
   - 核心引擎、LLM 流式客户端、Session 状态机与 Python REPL 内核全部托管在独立守护进程 `zig-agentd` 中（监听 `~/.zig-agent/agentd.sock`）。
   - TUI 作为轻量客户端随时 attach / detach，终端关闭不中断后台任务与 Python 变量状态；所有状态变更持久化到 `events.jsonl`。
4. **RLM 并行子 Agent 树**：
   - 在 Python REPL 内通过 `await rlm(...)` 发起并行或递归子任务，由 Zig 调度并发配额与独立上下文，TUI 支持树形监控与下钻查看子会话。
5. **Continual Harness（持续演化底座）**：
   - 支持 `AGENTS.md`、动态 `Skills` 发现与加载、`Memory` 持久化，以及 `/refine` 命令基于近期会话轨迹生成可审批的 Harness Diff 提案。

---

## 2. 目录结构规划

```text
zig-agent/
├── docs/
│   └── DESIGN.md                 # 本文档：核心架构、协议与交互规范
├── zig/                          # Zig 0.16 核心引擎与守护进程
│   ├── build.zig                 # 产出 zig-out/bin/agentd (及测试套件)
│   ├── main.zig                  # agentd 入口：守护化、PID 锁、信号管理
│   ├── protocol/                 # TUI <-> Daemon NDJSON 帧协议 & Python RPC 协议定义
│   ├── daemon/                   # Unix Socket 多客户端 Server、Session 订阅广播
│   ├── llm/
│   │   ├── responses.zig         # 在现有 responses.zig 基础上扩展 Tool Call & Reasoning 流式解析
│   │   └── sse.zig               # 复用现有 sse.zig
│   ├── session/                  # Session 状态机、上下文窗口管理、events.jsonl 持久化与恢复
│   ├── ptc/                      # Python 常驻子进程托管、双向 RPC 桥、宿主 fs/search/edit 执行器
│   ├── rlm/                      # 递归子 Agent 树调度、并发配额与汇总回传
│   └── harness/                  # Continual Harness (AGENTS.md、Skills 发现与动态加载、Memory、/refine)
├── python/
│   └── ptc_worker/               # 零外部依赖常驻 Python 3.12 异步 REPL 内核
│       ├── runtime.py            # Top-level await 执行器、stdout/stderr 实时流式捕获与防爆截断
│       └── sdk/                  # 预导入模块：fs.py, edit.py, search.py, sh.py, rlm.py, harness.py
└── src/                          # OpenTUI (@opentui/react) 客户端
    ├── index.tsx                 # 应用根入口（自动检测/拉起 agentd 并 attach 会话）
    ├── client/                   # Unix Socket 异步重连客户端与本地状态 Store
    └── components/               # Claude Code 风格 UI 组件库
        ├── Timeline.tsx          # 消息流：Thinking 折叠块、Markdown 回复、PTC 代码与输出单元
        ├── DiffApprovalModal.tsx # 基于 OpenTUI <diff> 的文件改动预览与 y/a/n 审批栏
        ├── SubagentPanel.tsx     # RLM 递归子 Agent 实时状态树与下钻视图
        ├── PromptBox.tsx         # <textarea> 多行输入、粘贴摘要、/ 命令自动补全菜单
        └── StatusBar.tsx         # Session ID | Python Kernel 状态 | Token/耗时 | 权限模式 (Ask/Auto)
```

---

## 3. 分层架构与进程模型

```text
+-------------------------------------------------------------------+
|  OpenTUI Client (Bun + @opentui/react@0.9.9)                      |
|  Timeline | DiffApprovalModal | SubagentPanel | PromptBox | Status|
+---------------------------------+---------------------------------+
                                  | Unix Socket (~/.zig-agent/agentd.sock)
                                  | NDJSON Streaming Protocol
+---------------------------------v---------------------------------+
|  zig-agentd (Zig 0.16.0 Daemon)                                   |
|  - Daemon Server & Multi-client Session Broadcast                 |
|  - Session State Machine & events.jsonl Persistence               |
|  - LLM Client (responses.zig + sse.zig)                           |
|  - PTC Bridge & Host Policy Gate (Ask / Auto-Edit / Plan)         |
|  - RLM Scheduler & Continual Harness (Skills / Memory / /refine)  |
+---------------------------------+---------------------------------+
                                  | Pipe / Stdin-Stdout NDJSON RPC
+---------------------------------v---------------------------------+
|  python/ptc_worker (Python 3.12.16 Async REPL Kernel)             |
|  - Persistent globals/locals namespace across turns               |
|  - Top-level await executor & stdout/stderr bounded capture       |
|  - Preloaded Host SDK: fs, edit, search, sh, rlm, harness         |
+-------------------------------------------------------------------+
```

### 3.1 进程生命周期与断线重连
1. 启动 `zig-agent` 时，Bun 客户端先探测 `~/.zig-agent/agentd.sock`（及 PID 锁 `~/.zig-agent/agentd.pid`）。
2. 若 `agentd` 未运行，客户端在后台拉起 `zig-out/bin/agentd --daemon` 并等待 socket 就绪。
3. 客户端发送 `attach` 请求（指定 `session_id` 或 `latest`）；`agentd` 先回放该会话 `events.jsonl` 中的历史快照，再持续推送增量事件流。
4. 任意时刻退出 TUI（`Ctrl+C` 两次或 `/detach`），`agentd` 与 Python REPL 内核继续保活；重新打开 TUI 即可恢复完整对话与 Python 内存态。

---

## 4. 核心协议设计（NDJSON）

### 4.1 TUI <-> `zig-agentd` 协议
每条消息为单行 JSON，包含 `type`、`session_id`、`seq` 与 `payload`：

| 方向 | `type` | 说明 |
| :--- | :--- | :--- |
| TUI → Daemon | `session.create` / `session.attach` / `session.list` | 创建、挂载或列出守护进程中的会话 |
| TUI → Daemon | `prompt.submit` | 提交用户输入或斜杠命令（`/vars`、`/sessions`、`/refine` 等） |
| TUI → Daemon | `approval.resolve` | 返回审批结果：`{ call_id, decision: "allow" \| "always" \| "reject", feedback? }` |
| TUI → Daemon | `mode.set` | 切换权限模式：`ask` \| `auto_edit` \| `plan` |
| Daemon → TUI | `llm.reasoning_delta` / `llm.text_delta` | 流式思考摘要与 Markdown 文本增量 |
| Daemon → TUI | `ptc.exec_start` / `ptc.stdout_delta` / `ptc.exec_end` | Python 代码块执行态、流式输出与截断提示 |
| Daemon → TUI | `approval.request` | 宿主拦截 `edit.*` / `sh.run`，携带 unified diff 与上下文供 TUI 审批 |
| Daemon → TUI | `rlm.tree_update` / `rlm.child_event` | 子 Agent 状态树更新与子会话流式日志 |
| Daemon → TUI | `vars.snapshot` | 响应 `/vars`，返回当前 Python 命名空间变量摘要（名称、类型、大小/预览） |
| Daemon → TUI | `harness.refine_proposal` | 响应 `/refine`，返回 `Skills` / `Memory` 的变更 diff 提案 |

### 4.2 `zig-agentd` <-> `ptc_worker` 双向 RPC
* **下行（Zig → Python）**：`exec`（执行一段含 top-level `await` 的 Python 代码）、`inspect_vars`（导出当前用户命名空间摘要）、`interrupt`（发送 `KeyboardInterrupt`）、`shutdown`。
* **上行（Python → Zig）**：
  - `stream`：实时 `stdout` / `stderr` 切片（超过单轮预算如 16KB 时在 Python 侧自动折叠提示并存入临时变量，避免撑爆上下文）。
  - `host_call`：SDK 函数（如 `edit.replace(...)`、`sh.run(...)`、`rlm.gather(...)`、`harness.load_skill(...)`）挂起当前协程 `Future`，等待 Zig 返回结果或审批拒绝异常。
  - `exec_result`：返回执行状态、耗时、异常栈或返回值摘要。

---

## 5. OpenTUI (`@opentui/react@0.9.9`) 组件映射

| UI 区域 | `@opentui/react` 原语与关键属性 | 职责 |
| :--- | :--- | :--- |
| 根布局与边框 | `<box flexDirection="column" borderStyle="rounded">` | 划分 Header、Timeline、Modal、PromptBox、StatusBar |
| 消息流滚动区 | `<scrollbox stickyScroll stickyStart="bottom">` | 自动粘滞底部滚动，支持长对话回溯 |
| Thinking / 回复 | `<markdown>` | 渲染推理摘要（可折叠）与助手最终回答 |
| PTC 代码与输出 | `<code filetype="python" streaming>` + `<line-number>` | 高亮 Python 代码块，支持 `Ctrl+O` 折叠/展开执行单元格 |
| 内联 Diff 审批 | `<diff view="unified" \| "split" showLineNumbers>` | 展示 `edit.*` 改动预览，配合 `y`/`a`/`n` 快捷键栏 |
| 命令/子 Agent 列表 | `<select>` | 用于 `/` 斜杠命令补全、`/sessions` 选择与 RLM 节点切换 |
| 多行输入框 | `<textarea>` | 支持多行粘贴折叠摘要、快捷键提交与历史回溯 |

---

## 6. 持久化与 Continual Harness

### 6.1 会话与事件存储（`~/.zig-agent/sessions/<id>/`）
* `meta.json`：会话标题、工作目录、创建时间、当前权限模式、绑定 Python 内核 PID。
* `events.jsonl`：Append-only 事件日志，记录每轮 Prompt、Reasoning、PTC Code、Host Call、审批决策、RLM 子树摘要与 Token 统计，支持崩溃恢复与任意客户端重放。

### 6.2 Continual Harness（`AGENTS.md` + `Skills` + `Memory`）
* **上下文注入**：会话启动时自动读取工作区 `AGENTS.md` 与用户级 Memory 摘要。
* **Skills 动态发现**：`zig/harness/` 扫描本地 skills 目录，模型可通过 `harness.list_skills()` / `harness.load_skill(name)` 按需加载，避免一次性塞满 System Prompt。
* **`/refine` 自进化闭环**：分析当前会话的纠错、重复命令与工具失败模式，生成 `Skills` 或 `Memory` 的 `<diff>` 更新提案，用户确认后直接落盘并刷新状态栏 `skills:` 计数。

---

## 7. 分阶段实施路线

1. **Phase 1：Zig Daemon 骨架 + 协议 + Python PTC 内核**
   - 搭建 `zig/protocol/`、`zig/daemon/` 与 `python/ptc_worker/`，跑通 `exec`、`inspect_vars` 与流式输出截断。
2. **Phase 2：LLM Responses 流式接入 + Host SDK 拦截审批**
   - 基于现有 `zig/responses.zig` 与 `zig/sse.zig` 扩展 `python_repl` 工具循环，打通 `edit.*` / `sh.run` 宿主挂起与审批恢复。
3. **Phase 3：OpenTUI 客户端组件落地**
   - 实现 `Timeline.tsx`、`DiffApprovalModal.tsx`、`PromptBox.tsx`、`StatusBar.tsx` 与 Unix Socket 重连 Store。
4. **Phase 4：持久化、RLM 子 Agent 树与 Continual Harness**
   - 补齐 `events.jsonl` 回放、`/sessions` 切换、`await rlm(...)` 树形调度与 `/refine` Harness 闭环。
