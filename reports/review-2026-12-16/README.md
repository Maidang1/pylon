# pylon（zig-agent）全仓代码评审报告

- 评审日期：2026-12-16
- 评审基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`（main，工作树干净）
- 范围：`zig/core`（47 文件 / 5.6K 行）、`zig/engine`（140 / 48K）、`zig/daemon`（17 / 2.5K）、`zig/clients`（155 / 38K，含 TUI、CLI、RPC、ACP、A2A、Trace、Shared）、`python/ptc_worker` + `python/tests`（合计 11.5K 行），以及构建、测试与文档一致性。合计约 94K 行 Zig + Python（不含 `.cache`、`site`、`node_modules`）。
- 方法：8 个分区评审（每区完整阅读源码并沿调用链交叉核对）+ 主评审统一做构建/测试基线、文档符号校验、死代码与重复项去重。分区明细见同目录 `A-agent-loop.md` … `H-python-kernel.md`。
- 口径：只有能给出具体触发路径的问题才计数；本报告区分「已实测/复现」与「代码路径证明」。除特别标注外，结论为静态代码路径证据。

## 0. 结论摘要

确认 **P0 = 3**、**P1 = 32**（原始 33 条，A-03 与 E-05 重复合并 1 条）、**P2 = 23**、**P3 = 3**（另有主评审补充 2 条），以及若干待确认项。

- 没有任何已确认的编译/测试阻断；build 通过、Python 148 测试通过、Zig 三个测试二进制（CLI 262、daemon 261、TUI 193）全部通过、`bun run typecheck` 通过。
- 最需要优先处理的是三条权限边界问题（P0）：项目 Hook 可把沙箱内写入变成 daemon 权限执行（D-01）；项目 MCP 的 `always_allow` 不在信任指纹里（D-02）；写入审批后只比内容、不重解析路径（D-03）。三者都与这个项目“沙箱 + 统一审批门”的核心安全模型直接冲突。
- P1 主要分布在：RLM/Factory 调度与状态、会话持久化/回滚/权限顺序、内核桥接的取消/进程回收/输出界限、TUI 输入焦点与内存生命周期、CLI/ACP/A2A/Trace 参数与事件语义、Python 快照与进程清理。
- 另有可复现的实际缺陷：`plan.implement` 在 attach 失败后仍启动新会话任务（E-01）、`/vars` 触发用户 `__class__` 属性会让 worker 直接退出（H-1）、dill 恢复的函数绑定旧 globals（H-2）、Factory Python 节点进程在 SIGKILL 后存活（H-3）。

## 1. 基线验证（主评审执行）

| 项目 | 结果 |
| --- | --- |
| `bun run build:zig` | 通过（约 9.4s） |
| `bun run test:py` | 148 tests OK（3 skipped） |
| Zig CLI 测试二进制 | 262 passed，2 skipped，0 failed |
| Zig daemon 测试二进制 | 261 passed，0 failed |
| Zig TUI 测试二进制 | 193 passed，0 failed |
| `bun run typecheck` | 通过 |
| `bun test`（E2E） | 588 pass，1 skip，0 fail，130 files（约 20.5 分钟） |

说明：`zig build test` 的输出可能包含 `failed command: .../test --cache-dir=... --listen=-` 及测试 stderr。经核对 Zig 0.17.1 构建运行器（`Maker.zig` 会为有 stderr 的步骤打印错误上下文，即使该步骤成功），这不是测试失败：`--summary all` 显示 24/24 steps succeeded、716/718 tests passed（2 skipped），exit 0。评审初稿曾把该输出误判为 flaky failure，特此更正。

## 2. P0：安全边界绕过（3 条）

### P0-1 项目 hook 配置可把沙箱内写入变成 daemon 权限执行（D-01）
- 证据：`zig/engine/extensibility/hooks/hooks.zig:332-347` 自动加载项目 `.pylon/settings.json`、`.claude/settings*.json`；`:747-775` 每个事件重新发现并直接 `shell.run(["/bin/sh","-c",cmd])`，无 policy/信任检查/沙箱包装。
- `zig/engine/policy/sandbox/sandbox.zig:94-96,117-120` 允许写 workspace（只保护 `.git`）；`hooks/tool_use.zig:13-20,57-67`、`loop.zig:522-539` 在会话启动和工具前后触发事件。
- 影响：在 `workspace_write`（ask/auto_edit/auto 模式）中模型可写项目 hook 配置，下一次事件由 daemon 以宿主权限执行；已克隆仓库自带的 hook 也会在会话启动时运行，未经过审批。
- 建议：项目 hook 默认不拥有无沙箱执行权（放入当前会话沙箱，或要求项目外、绑定内容的外部审批）。

### P0-2 项目 MCP 的 `always_allow` 不在信任指纹中（D-02）
- 证据：`zig/engine/mcp/config.zig:349-353` 对 user/project 都读 `always_allow`；`:181-197` `trustMatches` 只核对 URL/headers 或 command/args/cwd/env；`:505-516` 据此判定 trusted。
- 调用链：`registry.zig:881-897` → `kernel/tools.zig:999-1009` → `policy.zig:144-148` 在 ask/auto_edit/auto 下直接 allow（先于 auto reviewer）。
- 影响：已批准的项目 MCP server 只需在 `.mcp.json` 追加 `always_allow:["*"]`，after reload 仍 trusted，即可让有副作用工具免审批执行（plan 仍 deny）。

### P0-3 审批后只比较内容、不重新解析路径，可把批准的写入转向 workspace 外（D-03）
- 证据：`zig/engine/policy/policy.zig:233-272` 只在审批前计算 `full/real/inside/protected`；`zig/engine/kernel/tools.zig:438-458` 审批后仅 `changedSince(rp.full, current)`，`:465,517` 仍向 lexical `rp.full` 写入；`zig/core/fs.zig:33-45` 经中间目录的 symlink 会跟随。
- 影响：在用户等待审批的整段时间内，把中间目录换成指向 workspace 外的软链接（目标内容相同或双方原本都不存在）即可通过内容检查，由 daemon 写入沙箱外。
- 建议：审批完成后重新解析并比对真实目标与权限标志，目标变化就拒绝并要求重新审批；执行时用已验证的目录句柄/目标。与 C-4（稳定软链接被 atomic rename 替换）根因不同，分开修。

## 3. P1 清单（按主题分组，共 32 条）

### 3.1 Agent 循环 / RLM / Factory / 自主模式
- **A-01 同父并发等待过早恢复执行槽，可能使递归任务树死锁**（`scheduler.zig:1408-1426,1432-1447`）。`yieldSlotLocked` 对同一父的多个并发 `wait` 返回同一 Task，每个 wait 退出各自恢复槽；4 个父任务占满 `MAX_PARALLEL_SUBAGENTS=4` 后 queued 子任务无法启动。
- **A-02 Factory 把「已发取消」当成「已退出」，新旧 attempt 重叠**（`factory_runs.zig:784-791,345-355`；`scheduler.zig:1583` 早于子进程真实退出 `1268/1317-1318`）。与 `docs/factory-activity-rpc.md:74` 描述不符。
- **A-03 / E-05 `/review` 的 Git 调用仍执行 `core.fsmonitor` 命令**（重复项合并；`core/git.zig:54-78,140-158`；`agent/review.zig:37`）。只加 `color.ui=false`，`--no-ext-diff --no-textconv` 不阻止读取 index 时的 fsmonitor；已用无写入探针确认执行 marker，plan 模式走同一路径。
- **A-04 自主验收的工具输出被记成 `role=user`，污染安全 reviewer 的授权来源**（`autonomous.zig:102-106,81-84`；`context_window.zig:211,221,692-704`；`reviewer.zig:43-48,85-95`）。
- **A-05 自主验收快照遗漏锁文件等真实修复，且不 hash HEAD，跳过已修好的 gate**（`autonomous_snapshot.zig:8-11,21-35`；`autonomous.zig:143-149`）。
- **A-06 自主验收只等直系子代理，孙代理仍在写文件时也可能宣布 passed**（`autonomous.zig:124-149,173-177`；`scheduler.zig:1090-1092`）。
- **A-07 文本回合中途 steer 附图不启用 `imageModel`，图片被静默省略**（`loop.zig:788,815`；`steering.zig:252-256`；`model_routing.zig:247-255,274`）。
- **A-08 旧回合解锁后再发 idle，可能覆盖新回合的 running 状态**（`steering.zig:269-295`；`session.zig:827-831`）。

### 3.2 会话持久化 / 回滚 / 权限
- **B-01 压缩后的 fork 与 JSONL 导入丢失 `retained` 保留消息**（`archive.zig:13,74-80,109-113,221-225`；`context_window.zig:148-159`）。
- **B-02 文件恢复失败仍无条件删除 pending，重启无法续做**（`rewind.zig:277-281,344-347,443-447`；`shadow_git.zig:502-526`；与 `rewind.zig:593-602` 保留 pending 的处理不一致）。
- **B-03 undo/redo 之后追加元数据（如 rename、session_info）会使已提交的恢复被当成未提交并删掉 pending**（`rewind.zig:568-575`；`session.zig:449-456`；`dispatch_sessions.zig:87-93`）。
- **B-04 权限模式变更与落盘顺序可反转**（`approval_gate.zig:101-125`；`session.zig:228-229`；`journal.zig:416-418`）；`setSkillVisibility` 同类（`session.zig:1079-1101`）。双连接可出现实时 `plan`、重启后 `full_access`。

### 3.3 内核桥接 / LLM
- **C-1 取消 `rlm.wait` 不取消宿主等待，持续占用 host call 配额（16 次超时后所有 SDK 调用被拒）**（`kernel/tools.zig:275,824-829`；`bridge.zig:1038-1047,1064-1071`；`scheduler.zig:1432-1448`）。
- **C-2 stderr 按整行无界缓存；无换行输出丢失或串到后续 cell**（`bridge.zig:936-953,967-981,728-754`）。8 KiB/16 KiB 截断都在拿到换行之后才发生。
- **C-3 脱离 worker 进程组、继承 stderr 的子进程会阻塞 kernel 回收**（`bridge.zig:413-427`；`path spawn pgid=0` 154-164；`process.zig:31-32`）。`reapLocked` 无期限等 readers EOF；`start_new_session=True` 子进程继承 fd2 时即可复现。
- **C-4 编辑 symlink 时覆写链接本身（atomic rename），却报告目标已更新**（`kernel/tools.zig:489-517,441-465`；`core/fs.zig:33-45`）。

### 3.4 扩展性 / MCP / 管理命令
- **D-04 `plugin remove --local` 会沿项目 `.pylon/plugins` 软链接删除用户插件**（`manage_plugin.zig:100-106,630-649`）。
- **D-05 npm 插件安装只复制顶层包，删掉被 npm hoist 到父级 `node_modules` 的依赖**（`package_source.zig:162-164`；`manage_plugin.zig:223-225,334-335,373`）。
- **D-06 MCP stdio 的 stdout/stderr 行缓冲没有实际大小上限**（`stdio.zig:243-267,270-287`；`MAX_LINE_BYTES` 仅在换行/EOF 后检查）。

### 3.5 daemon / 协议
- **E-01 `plan.implement` 带 launch options 时 attach 失败仍启动新会话 turn（已实测复现）**（`dispatch_turns.zig:51-56`；`server.zig:675-677`；`session.zig:288-293`）。
- **E-02 `session.close` 不占生命周期独占状态，会与新 turn 竞争并停掉其内核**（`worker_close.zig:39-66`；`dispatch_turns.zig:155-164,190`；`turn_controller.zig:49-58`）。

### 3.6 TUI
- **F-01 `/config` API key 编辑会被异步 `question.request` 抢占，粘贴的密钥可能变成 `question.resolve` 回答发给模型**（`state_commands.zig:519-531`；`main.zig:273-275,284-295`；`panel_ui.zig:227-257,779-780`）。
- **F-02 忙碌时提交 `/search`、`/verify` 不发送任务却清空草稿**（`main.zig:470-478`；`state_commands.zig:425-429,663-673,474-478`）。
- **F-03 compaction 删除可见时间线条目却不释放 arena 内存**（`state_timeline.zig:38-47,128-129,141-146,235-241`；`state.zig:117-148,267-294`）。
- **F-04 外部编辑器 Ctrl+Z 后编辑器停止但 TUI 阻塞在 `child.wait`**（`external_editor.zig:27` 等）。

### 3.7 CLI / ACP / A2A / Trace
- **G-01 headless `--jsonl` 把所有已输出事件保留在启动 arena 到进程结束**（`cli/main.zig:14-21`；`streaming.zig:239-242,285-287,328-330`）。
- **G-02 ACP 接受但不发送全局 launch 覆盖（`--model/--provider/--api-key/--system-prompt` 等）**（`cli/main.zig:53-59,170`；`acp/acp.zig:319,367-369`）。
- **G-03 A2A 在根 turn 结束后丢弃后台子任务的审批/提问，任务可能无限等待**（`a2a/daemon.zig:148-165,84-91`；`approval_gate.zig:289-311`；`questions.zig:85-104`）。
- **G-06 Trace 按 cell 起始顺序分析跨 cell 异步调用，旧 check 可能认证后来的修改**（`trace/trace_history.zig:211-212`；`trace/trace_improvements.zig:127,193-216,260-264`）。

### 3.8 Python 内核 & SDK
- **H-1 `/vars` / exec_result 的变量预览会执行用户 `__class__` 属性，使 worker 直接退出且没有 exec_result（真实 worker 复现）**（`runtime.py:294-297,312-318,424,465-468`）。
- **H-2 dill 快照恢复的函数绑定旧 globals，不回绑当前 REPL namespace（组件复现）**（`state.py:74,101-115,226-228`）。
- **H-3 强杀 kernel 后 Factory Python 节点进程组存活（进程级复现）**（`sdk/factory_python.py:33-47`；对照 `sdk/terminal.py:29-39,82-86`）。

## 4. P2 / P3 / 主评审补充

P2（23 条，详见分区报告）：
A-09（failover 计费按主 endpoint）、B-05（导出遗漏 custom message）、C-5（LLM README 把 incomplete 写成成功）、D-07（插件开关锁错作用域）、D-08（损坏插件诊断丢失）、D-09（marketplace 重复 free，arena 掩盖）、D-10（项目插件技能跳过目录边界）、D-11（frontmatter Unicode 转义）、D-12（技能索引降级后超 8KiB）、D-13（refinement 写出非法文件）、E-03（统一 diff 丢失末尾换行，审批看不到真实字节改动）、F-05（模型刷新覆盖用户新选择）、G-04（ACP 忽略 `--no-session`）、G-07/G-08/G-09（Trace 漏 branch_summary / 误标 retained / 漏 custom message）、G-10（Prime steering 丢 admissionId）、G-11（Prime 忽略其他连接压缩）、G-12（Prime 切分支回放追加到旧历史）、G-13（Prime 队列删除不释放正文/图片）、G-14（Prime execute_bash 流式丢输出末尾）、H-P2-1（Factory validate 不解析 harness 引用）、H-P2-2（stdout 捕获器缺文本流接口）。

P3（分区 3 条）：C-6（LLM README SSE 链接过期）、E-04（顶层 README `lockHome`/`file_mutex` 过期）、G-05（临时 daemon 启停逻辑重复）。

主评审补充：
- **M-1 死代码**：`zig/clients/tui/state/span_activity.zig`（75 行）自 `3110f78` 起无任何引用/导入；TUI 重构后遗留。
- **M-2 文档符号漂移**：`zig/engine/session/README.md:20` 引用 `store.zig:atomicCreateFile`（实际在 `zig/core/fs.zig:29`）；`zig/engine/mcp/README.md` 引用 `registry.zig:McpRegistry.parseServerEntry / loadTrustMap / McpRegistry.loadConfigFile`（现位于 `config.zig` / `server_entry.zig`）；`zig/engine/agent/README.md` 引用 `long_tasks.zig:Control`（当前无该符号）。另 README.md:25,27 与 llm README 见 E-04、C-5、C-6。

## 5. 待确认项（未计入缺陷数）

- Linux `/proc` 暴露的宿主进程边界（`sandbox.zig:88` 无 PID namespace；未实测）。
- MCP HTTP SSE 收到 result 后仍等 EOF，可能把成功覆盖成 timeout（`mcp/http.zig:327-335`、`client.zig:433-447`；需 mock 验证）。
- 审批「已 allow 但未消费」后 `mode.set` 是否应使请求失效（`approval_gate.zig:106-107,298-304`）。
- daemon 关机与并发 `workspace.select`/`Runtime.workspace` 初始化的交错（`daemon/main.zig:169-172`；`runtime.zig:175,208-240`）。
- undo/redo 提交后追加元数据的崩溃窗口（已由 B-03 主报）；取消传播是否应越过已完成中间代理；journal.add OOM 路径双重释放（`journal.zig:388-389,179-180`）；内核快照切换失败提示可能与实际不一致（`rewind.zig:676-683`）；`approval_gate` / 后台任务等其余线索见各分区报告。

## 6. 建议修复顺序

**第一批（安全边界，改动集中、优先级最高）**
1. D-01 项目 hook：限定沙箱执行或绑定内容的外部信任。
2. D-02 项目 MCP `always_allow` 纳入信任指纹或只允许用户作用域。
3. D-03 审批后重解析真实路径（并用已验证目标写入）。
4. A-03/E-05 只读 Git 调用关闭 `core.fsmonitor`（可顺带检查 `autonomous_snapshot.zig:8` 的现成先例）。
5. C-4 / C-1 / C-2：symlink 写入语义、wait 取消传递、stderr chunk 读取与界限。

**第二批（正确性，按真实用户路径）**
6. E-01（attach 失败不得继续接受 turn）、E-02（close 与 turn 互斥）。
7. B-01/B-02/B-03/B-04（归档 retained、pending 语义、元数据竞争、权限落盘顺序）。
8. A-04/A-05/A-06（自主验收输入边界与等待范围）、A-01/A-02（RLM/Factory 生命周期）。
9. F-01/F-02（TUI 输入焦点和草稿）、G-01/G-02/G-03、H-1/H-2/H-3。

**第三批（P2/P3 与体验）**
10. 各分区 P2 逐条处理；清理 M-1 死文件，修正 M-2 文档符号，并追加对应的回归测试（每条 P1 报告已给出最小测试缺口）。

## 7. 局限

- 绝大多数 P1/P2 为静态代码路径证明，未逐条在真实 daemon 上做调度时序复现；报告中的“已实测/复现”仅限各条明确标注项（E-01、A-03 探针、H-1/H-2/H-3 等）。
- 未评审 `site/`、`dist/`、`node_modules/`、`.zig-cache` 生成物；未做性能基准、跨平台（Linux bwrap）实测。
- 分区报告包含各自的阅读清单和更完整的复现步骤/测试缺口；本文件是去重后的汇总。

## 8. 分区报告

- `A-agent-loop.md` — `zig/engine/agent/`（P1 8 / P2 1）
- `B-session-store.md` — `zig/engine/session/`（P1 4 / P2 1）
- `C-kernel-llm.md` — `zig/engine/kernel/` + `zig/engine/llm/`（P1 4 / P2 1 / P3 1）
- `D-ext-mcp-policy.md` — `zig/engine/extensibility/` + `mcp/` + `policy/`（P0 3 / P1 3 / P2 7）
- `E-core-daemon.md` — `zig/core/` + `zig/daemon/`（P1 3 / P2 1 / P3 1）
- `F-clients-tui.md` — `zig/clients/tui/`（P1 4 / P2 1）
- `G-clients-cli-rpc.md` — `zig/clients/{cli,rpc,acp,a2a,trace,shared}/`（P1 4 / P2 9 / P3 1）
- `H-python-kernel.md` — `python/ptc_worker/` + `python/tests/`（P1 3 / P2 2）
