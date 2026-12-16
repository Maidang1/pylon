# F — TUI 全量只读评审

## 概述

- 评审版本：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。
- 范围：`zig/clients/tui/` 全部 72 个文件。主评审覆盖主循环、transport、核心 reducer、renderer、components 和 side questions；三个只读子评审分别覆盖输入/终端、其余 state/panels、各浏览器。
- 结论：**P0 0 条、P1 4 条、P2 1 条、P3 0 条**。
- 下列发现均为**代码路径确认，未做对应的端到端行为复现**。父评审统一运行的 TUI 测试二进制结果为 193 passed、0 failed；测试通过不覆盖下列交错场景。
- 未修改源码、配置或常量，未提交代码。仅写本报告。按本地单用户场景评审，未将恶意协议帧、极端深度或纯 OOM 清理路径当作主要缺陷。

## P0

未发现有充分证据的 P0。

## P1

### F-01：API key 输入会被异步问题抢占，密钥可能作为回答发给模型

**严重度：P1；置信度：高；验证：代码路径确认。**

**位置与证据：**

- `zig/clients/tui/state/state_commands.zig:519-531`：允许工作期间打开 `/config` 或裸 `/login`，没有 busy 限制。
- `zig/clients/tui/main.zig:273-275`：只要收到 decision，`focusedPanel()` 就选择 `approvals`，不保留 config 密钥编辑的输入焦点。
- `zig/clients/tui/main.zig:284-295`：独占输入保护仅针对 `s.mcp_ui.captures()`，不包括 API config 的 `secret`。
- `zig/clients/tui/panel_ui.zig:227-238`：`editField()` 优先返回 question 的 draft，之后才判断 config secret。
- `zig/clients/tui/panel_ui.zig:244-257`：问题到来后的 paste 被当作自定义回答。
- `zig/clients/tui/panel_ui.zig:779-780`、`zig/clients/tui/state/state_panels.zig:500-507`：Enter 将该 draft 通过 `question.resolve.answer` 发出。
- 辅助调用链：`zig/engine/session/questions.zig:49-59,110` 将答案序列化并作为 `ask_user` 的结果返回。

**触发与影响：**

主 agent 或子 agent 仍在工作时，用户打开 `/config` 并选择 API key。若 `question.request` 恰好在粘贴前到达，随后粘贴的完整密钥会进入问题回答框，按 Enter 后成为模型工具结果，而不是 `config.set`。分段键入也会泄露抢占之后的字符。这是输入路由错误，不只是掩码显示问题。

**建议：**

让 config 密钥编辑像 MCP token 编辑一样独占输入，直到明确保存或取消。暂存异步 question/approval，不夺取密钥输入焦点。断线或 attach 时清除密钥并明确取消编辑。增加「编辑 API key → 收到 question → 粘贴 → Enter」回归测试，断言密钥不进入 `question.resolve`。

### F-02：忙碌时提交 `/search`、`/verify`，任务未发送但草稿被清空

**严重度：P1；置信度：高；验证：代码路径确认。**

**位置与证据：**

- `zig/clients/tui/main.zig:470-478`：builtin 在 busy/pending 提交保护之前执行；返回 `clear_text` 后直接 `p.clearText()`。
- `zig/clients/tui/state/state_commands.zig:425-429`：`start()` 遇到 busy 或 pending_turn 时直接返回，无通知、无失败结果。
- `zig/clients/tui/state/state_commands.zig:663-673`：合法 `/verify TASK --gate COMMAND` 和 `/search QUESTION` 均调用该 `start()`。
- `zig/clients/tui/state/state_commands.zig:474-478`：dispatch 返回后，这两条命令无条件返回 `clear_text`。
- 对照 `zig/clients/tui/main.zig:483-492`：普通 prompt 会先 `markPending()`，失败时恢复；上述 builtin 不经过这条路径。

**触发与影响：**

当前任务仍忙碌，或上一次 prompt 尚未获接收确认时，输入合法 `/search ...` 或 `/verify ...` 并提交。`start()` 不追加任何 RPC，但调用方仍清空输入；长任务描述直接丢失，用户也看不到拒绝原因。即使空闲时发出了 RPC，这些 builtin 也没有普通 prompt 的 pending 草稿备份，服务器拒绝时不能按普通提交方式恢复。

**建议：**

把会发起模型 turn 的 builtin 纳入普通提交的 admission/草稿生命周期，或让 dispatch 显式返回「未发送，保留草稿」。不要让静默返回表示成功。增加经由真实 `App.submit` 的 busy、pending 和拒绝测试；仅断言 `State.submit` 发出的 frame 无法发现清空编辑器的问题。

### F-03：compaction 删除可见时间线，却不释放旧正文及输出

**严重度：P1；置信度：高；验证：所有权路径确认，未测量 RSS。**

**位置与证据：**

- `zig/clients/tui/state/state_timeline.zig:38-47`：文本和 stdout/stderr 的增长 buffer 分配在 session arena。
- `zig/clients/tui/state/state_timeline.zig:128-129,235-241`：流式内容与完成内容均使用 `s.a()` / `s.str()`。
- `zig/clients/tui/state/state_timeline.zig:141-146`：`compact.summary` 只清空 `entries` 并放入 summary，没有释放被删条目的 arena 分配。
- `zig/clients/tui/state/state.zig:142-148`：`s.a()`、`s.str()` 使用同一个 `State.arena`。
- `zig/clients/tui/state/state.zig:117-135,267-294`：该 arena 只在整个 State 析构或重新 attach 时释放。

**触发与影响：**

在同一个长驻 TUI 会话中持续运行有大量输出的任务，并多次自动或手动 compact。屏幕上只保留摘要，旧 Entry 已不可访问，但其文本和输出仍占内存，直到重连、切会话或退出。内存随历次已删除的输出累计，而不是随当前可见历史规模稳定。这里不是「退出时忘记 free」，而是已丢弃数据的生命周期过长。

**建议：**

为时间线使用可单独回收的所有权，例如独立 timeline arena，或逐 Entry 管理 buffer；compact 后只保留摘要及仍引用的数据。无需增加淘汰策略或字节偏移缓存。用计数 allocator 测试反复「追加大量输出 → compact」，确认仍存活的分配不随旧时间线持续增长。

### F-04：外部编辑器 Ctrl+Z 后，编辑器停止但 TUI 阻塞在 wait

**严重度：P1；置信度：高；验证：调用链及 Zig wait 实现确认，未运行作业控制 E2E。**

**位置与证据：**

- `zig/clients/tui/main.zig:385-386` → `zig/clients/tui/external_editor.zig:62`：Ctrl+G 同步运行外部编辑器。
- `zig/clients/tui/external_editor.zig:30-40`：交接期间只临时替换 SIGINT，没有替换已安装的 SIGTSTP handler。
- `zig/clients/tui/external_editor.zig:19-27,31-32`：编辑器与 TUI 共用进程组，父进程同步调用 `child.wait(io)`。
- `zig/clients/tui/terminal_io.zig:11-14,151-152`：SIGTSTP 被 TUI 捕获后只设置 `suspend_requested`。
- `zig/clients/tui/terminal_io.zig:310-317`：只有回到 `nextEvent()` 后才消费该标记并暂停 TUI。
- 本机 Zig 0.17.1 的 `std/Io/Threaded.zig:15778-15790` 使用 `wait4(pid, &status, 0, ...)`，EINTR 后继续等待；不返回子进程的 stopped 状态。

**触发与影响：**

从正常交互 shell 启动 Pylon，设置 `EDITOR=vi`，Ctrl+G 进入编辑器后按 Ctrl+Z。编辑器停止，TUI 却只记录暂停标记并继续等待编辑器退出。主循环无法处理该标记，shell 也等不到整个前台作业停止，不能正常返回 shell 后再 `fg`。通常需要从另一个终端发送 SIGCONT 才能恢复。

**建议：**

交给外部编辑器期间保存并临时恢复正常 SIGTSTP 行为，编辑器结束后再恢复 TUI handler；或让等待路径显式处理 stopped 状态并暂停整个前台作业。增加真实交互 shell 下的 Ctrl+G → Ctrl+Z → fg → 保存退出测试。

## P2

### F-05：模型刷新回复覆盖刷新期间用户的新选择

**严重度：P2；置信度：高；验证：代码路径确认。**

**位置与证据：**

- `zig/clients/tui/model_picker.zig:221-225`：Ctrl+R 把当时高亮的模型 key 存入 `refreshing`。
- `zig/clients/tui/model_picker.zig:159-172,249-254`：刷新期间仍可导航、点击或修改搜索，但这些操作不更新或清除旧 `refreshing`。
- `zig/clients/tui/model_picker.zig:144-153`：回复到达后，`choices()` 无条件按旧 key 重设 index。
- `zig/clients/tui/model_picker.zig:249-263`：Enter 也先调用 `choices()`，随后保存重设后的模型。

**触发与影响：**

列表为 main、m-2、m-10，先高亮 m-2 并 Ctrl+R；等待回复时移动到 m-10。回复到达后，即使列表顺序未变，高亮仍会退回 m-2。快速按 Enter 可能保存旧模型而非用户刚选中的模型。修改搜索后，只要旧模型仍匹配，也会发生回跳。

**建议：**

刷新时保留最新的明确选择，而不是锁定请求发起时的选择。导航/点击更新待恢复的模型身份，搜索或切 source 时清除旧身份。保留「只刷新、不导航」时跨排序按 ID 恢复选择的行为，并补延迟回复期间导航的测试。

## P3

未单列清理项，避免用低价值风格意见稀释真实问题。

## 待确认

- 未确认其它可交付缺陷。未把 `&(self.job orelse return false)` 报作 Job 副本问题；核查后该写法保留可变 payload 地址。
- 未把未显式销毁 editor/text view 报作泄漏；pinned OpenTUI 的父对象销毁会级联清理 view。
- 未把 PTC 完成帧抑制重复输出报作普通 stderr 丢失；父评审协调 kernel 评审确认正常 stdout/stderr/subprocess 输出均有 delta。原生 fd2 无换行尾部的 kernel 问题由对应区域评审负责，不在此重复记账。
- 父评审曾观察到一次总 `test:zig` 命令失败而未捕获具体用例；之后 TUI 测试二进制 193 个测试全通过。本报告没有证据把首次失败归因于上述某条发现。

## 已检查清单

以下为本评审组实际全文阅读的 TUI 文件（含测试段）；「主」指主评审，「输入」「面板」「浏览器」指三个只读子评审。部分文件被交叉复核。

- `zig/clients/tui/client.zig`（主）
- `zig/clients/tui/client_host.zig`（主）
- `zig/clients/tui/client_media.zig`（主）
- `zig/clients/tui/code_highlight.zig`（主）
- `zig/clients/tui/components/composer.zig`（主）
- `zig/clients/tui/components/modal.zig`（主）
- `zig/clients/tui/components/palette.zig`（主）
- `zig/clients/tui/components/sessions.zig`（主）
- `zig/clients/tui/components/status.zig`（主）
- `zig/clients/tui/components/transcript_entries.zig`（主）
- `zig/clients/tui/components/variables.zig`（主）
- `zig/clients/tui/daemon.zig`（主）
- `zig/clients/tui/effort_picker.zig`（浏览器）
- `zig/clients/tui/external_editor.zig`（主、输入）
- `zig/clients/tui/factory_diagram.zig`（浏览器）
- `zig/clients/tui/factory_files.zig`（浏览器）
- `zig/clients/tui/factory_markdown.zig`（浏览器）
- `zig/clients/tui/factory_mermaid.zig`（浏览器）
- `zig/clients/tui/factory_view.zig`（浏览器）
- `zig/clients/tui/heartbeat_commands.zig`（浏览器）
- `zig/clients/tui/heartbeat_view.zig`（浏览器）
- `zig/clients/tui/keybindings.zig`（输入）
- `zig/clients/tui/main.zig`（主）
- `zig/clients/tui/model_picker.zig`（主、浏览器）
- `zig/clients/tui/panel_rows.zig`（主）
- `zig/clients/tui/panel_ui.zig`（面板）
- `zig/clients/tui/prompt.zig`（输入）
- `zig/clients/tui/prompt_editor.zig`（输入）
- `zig/clients/tui/prompt_media.zig`（输入）
- `zig/clients/tui/prompt_paste.zig`（输入）
- `zig/clients/tui/prompt_stash.zig`（输入）
- `zig/clients/tui/renderer/surface.zig`（主）
- `zig/clients/tui/renderer/text.zig`（主）
- `zig/clients/tui/renderer/transcript.zig`（主）
- `zig/clients/tui/session_actions.zig`（浏览器）
- `zig/clients/tui/session_browser.zig`（浏览器）
- `zig/clients/tui/session_content.zig`（浏览器）
- `zig/clients/tui/shell_ui.zig`（主）
- `zig/clients/tui/side_questions.zig`（主）
- `zig/clients/tui/state/autonomous.zig`（主）
- `zig/clients/tui/state/factory.zig`（面板）
- `zig/clients/tui/state/mcp_catalog.zig`（面板）
- `zig/clients/tui/state/mcp_connections.zig`（主、面板）
- `zig/clients/tui/state/mcp_login.zig`（主、面板）
- `zig/clients/tui/state/model_catalog.zig`（面板）
- `zig/clients/tui/state/new_session.zig`（主）
- `zig/clients/tui/state/plugin_actions.zig`（面板）
- `zig/clients/tui/state/plugin_search.zig`（面板）
- `zig/clients/tui/state/provider_login.zig`（面板）
- `zig/clients/tui/state/queued.zig`（主）
- `zig/clients/tui/state/resources.zig`（面板）
- `zig/clients/tui/state/span_activity.zig`（面板）
- `zig/clients/tui/state/state.zig`（主）
- `zig/clients/tui/state/state_commands.zig`（主）
- `zig/clients/tui/state/state_json.zig`（面板）
- `zig/clients/tui/state/state_panels.zig`（面板）
- `zig/clients/tui/state/state_session.zig`（主）
- `zig/clients/tui/state/state_timeline.zig`（主）
- `zig/clients/tui/state/traces.zig`（面板）
- `zig/clients/tui/state/update.zig`（面板）
- `zig/clients/tui/state/usage_costs.zig`（面板）
- `zig/clients/tui/step_summary.zig`（主）
- `zig/clients/tui/terminal.zig`（输入）
- `zig/clients/tui/terminal_io.zig`（主、输入）
- `zig/clients/tui/terminal_markdown.zig`（主）
- `zig/clients/tui/terminal_settings.zig`（输入）
- `zig/clients/tui/theme.zig`（主）
- `zig/clients/tui/themes.zig`（主）
- `zig/clients/tui/tree_browser.zig`（浏览器）
- `zig/clients/tui/tree_list.zig`（浏览器）
- `zig/clients/tui/view.zig`（主）
- `zig/clients/tui/workspace.zig`（主）

辅助全文阅读：根 `AGENTS.md`、`README.md`；`docs/prompt-editor.md`、`docs/terminal-bindings.md`、`docs/media-attachments.md`、`docs/queued-messages.md`、`docs/branch-switching.md`、`docs/session-browser.md`、`docs/tree-browser.md`、`docs/model-picker.md`；`zig/core/protocol/pending.zig`、`zig/engine/session/questions.zig`、`zig/clients/shared/heartbeat.zig`、`zig/engine/agent/rlm/messaging.zig`；子评审还全文阅读了 `tests/prompt_editor.test.ts`、`tests/terminal_bindings.test.ts` 和 `scripts/prepare-opentui.sh`。

辅助定点核查：CLI 终端交接、shared client、模型目录、session manager/event log、long_tasks、process/provider_auth 的调用位置；TUI 集成测试名称及覆盖点；pinned OpenTUI 的销毁逻辑和本机 Zig `Child.wait` 实现。不将这些定点核查声称为对应区域的全量审阅。
