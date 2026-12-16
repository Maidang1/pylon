# G：CLI / RPC / ACP / A2A / Trace / Shared 只读评审

## 概述

- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`。
- 范围：`zig/clients/{cli,rpc,acp,a2a,trace,shared}/`；仅为核对调用链读取必要的 daemon/session 文件。
- 已确认：**P0 0 项，P1 4 项，P2 9 项，P3 1 项**。含在报告收敛时回传的并行子评审结果；来源逐项标注。
- 本报告的发现均为**静态代码路径确认**，没有将推断写成运行时实测复现。
- 未修改源码、未 commit、未调整任何常量。仅写本报告。
- 父评审统一执行基线验证，已告知 build 通过、CLI Zig tests 262 passed、daemon tests 193 passed、Python tests 148 passed。本区域没有重复跑全量构建或测试。
- 对短命 CLI 使用启动 arena 的普通分配不按泄漏报告；以下内存问题限定在持续流式输出的真实长运行路径。

## P0

未确认 P0。

## P1

### G-01：Headless JSONL 把所有已输出事件保留到进程结束

- **证据**：`zig/clients/cli/main.zig:14-21` 创建整个 CLI 调用共用的 arena，并设为 `ctx.allocator`。
  `zig/clients/cli/streaming.zig:239-242` 虽然创建并逐帧 reset `frame_arena`，但
  `zig/clients/cli/streaming.zig:285-287` 将事件交给 `jsonLine(ctx, event)`；
  `zig/clients/cli/streaming.zig:328-330` 用 **ctx.allocator** stringify 后直接输出，没有回收该字符串。
- **影响**：`exec --jsonl` 的每个 delta、工具结果及其他事件都另存一份到启动 arena。
  消费者即使及时读取 stdout，CLI 内存仍随累计 JSONL 字节数增长，逐帧 arena 不能解决。
  长 autonomous 任务、输出较多的工具流会不断占用内存，严重时被系统终止。
- **最小路径证明**：`turn` 收到序号非零的事件 → `consume` → `jsonLine` →
  `core.stringify(ctx.allocator, value)`；该分配没有 free，也没有在循环中 reset 启动 arena。
- **建议**：用调用方的逐帧 scratch allocator 做序列化，或直接向 stdout writer 流式编码。
  仅对最终 answer/outcome 等跨帧状态保留 owned copy。
- **测试缺口**：`streaming.zig:405-423` 只测试完成状态，不检查长流输出的 allocator 容量。
  增加多轮 JSONL 输出的内存生命周期测试，而不是仅检查 socket 帧 arena。
- **验证方式 / 置信度**：静态所有权路径确认 / 高。

### G-02：ACP 接受全局模型和指令覆盖，却不发送给 daemon

- **证据**：`zig/clients/cli/main.zig:53-59` 对所有模式解析 launch flags，
  `zig/clients/cli/launch.zig:65-95` 保存 provider/model/api_key/thinking/resources 到 `ctx.launch_options`；
  `zig/clients/cli/main.zig:170` 随后直接进入 ACP。
  ACP 的 `zig/clients/acp/acp.zig:319` 发出的 `workspace.select` 只有 path/questions/tool_images，
  没有 launch；`zig/clients/acp/acp.zig:367-369` 创建 session 时也没有补上。
  对比共享 CLI 连接正确发送 launch 的 `zig/clients/shared/client.zig:104`。
- **影响**：例如 `pylon-agent --model X --thinking high acp` 成功启动，但请求仍使用默认配置。
  `--provider`、`--api-key`、`--system-prompt`、`--no-context-files` 等同样被静默忽略，
  用户无法按编辑器启动配置选择模型、凭据及上下文资源。
- **文档一致性**：`docs/launch-options.md:10` 声明 launcher 在 workspace selection 发送 overrides，
  包括连接已启动 daemon 的情况；ACP 的这条路径不满足该描述。
- **建议**：ACP workspace.select 显式携带 `s.ctx.launch_options`，与 shared/client 的行为一致。
  若某个选项刻意不支持 ACP，应在入口拒绝，而不是接受后丢弃。
- **测试缺口**：`zig/clients/acp/acp_tests.zig:157-219` 验证 opening/workspace/replay，
  但没有给 Context 设置 launch_options；`tests/launch_options.test.ts:33-100` 验证的是普通 CLI。
  应从真实 CLI 入口启动带覆盖参数的 ACP，检查 mock provider 收到的 model/credentials/instructions。
- **验证方式 / 置信度**：静态参数传递路径确认 / 高。

### G-03：A2A 在根 turn 结束后丢弃后台子任务审批，导致任务一直等待

- **证据**：`zig/clients/a2a/daemon.zig:158-159` 收到 turn.finished 后保存 outcome；
  `zig/clients/a2a/daemon.zig:148-154` 随后只处理 daemon.status，
  从而跳过 `zig/clients/a2a/daemon.zig:162-165` 的 approval 拒绝和 question 取消。
  同时 `zig/clients/a2a/daemon.zig:84-91` 要等 bg.list 确认后台任务已清空才返回。
- **真实触发序列**：root 启动后台 child 后先给最终答复 → adapter 收到 turn.finished/idle →
  bg.list 仍显示 child running → child 后续写操作需要审批，或调用 askUser → adapter 丢弃请求 →
  child 不结束，A2A 也等不到 quiet。
- **等待链证据**：子任务审批由根 session 发布，见
  `zig/engine/session/approval_gate.zig:207-230`；
  `zig/engine/session/approval_gate.zig:289-311` 只等显式 decision 或取消，没有自动超时。
  问题由根 session 发布，见 `zig/engine/session/questions.zig:90-104`；
  仅初始 clients==0 时直接返回（同文件 `:85-86`），
  最后 detach 才会取消未答问题（同文件 `:30-38`）。A2A 在等待阶段仍保持连接。
- **影响**：SendMessage / SSE 一直未终止，同一 context 的后续 FIFO 任务也无法执行。
  准确说是**可无限等待，直到外部 CancelTask、人工 resolve 或 daemon 退出**，不是不可恢复的死锁。
- **建议**：将 approval.request/question.request 的拒绝/取消移到 outcome 判断前，
  等待后台清空期间继续处理；保持对后续 turn 模型输出的隔离。
- **测试缺口**：补 root 已完成、后台 child 随后才发 approval/question 的集成序列。
  纯文本 A2A mock 无法覆盖此路径。
- **验证方式 / 置信度**：静态完整等待链确认 / 高；A2A 子评审与本评审均复核核心路径。

### G-06：跨 cell 异步调用被按 cell 起始顺序分析，旧检查会认证后来的修改

- **证据**：`zig/clients/trace/trace_history.zig:211-212` 将晚到 host.call 归入起始 cell；
  `zig/clients/trace/trace_improvements.zig:127` 按 steps 顺序处理，`:193-216` 记录 passing check，
  `:260-264` 见 edit 后清空 check。`zig/engine/kernel/bridge.zig:1113-1115` 明确支持跨 cell 异步任务。
- **触发**：cell A 启动等待 gate 的 edit task 后返回；cell B 先执行成功检查，再释放 gate 并 await A。
  真正顺序是 B.check→A.edit，投影却是 A(edit)→B(check)。分析最终把修改前的检查视为验证。
- **影响**：遗漏 unverified_edit；两次同类 completed turn 可进入 trace_skills 的技能草稿证据。
- **建议**：显示可按 exec_id 分组，验证分析必须按原始 journal 顺序；只接受最后修改之后的检查。
- **验证方式 / 置信度**：Trace 子评审静态完整调用链确认 / 高；本评审完整读了分析器，未运行复现。

## P2

### G-04：ACP 静默接受但忽略 `--no-session`

- **证据**：`zig/clients/cli/launch.zig:37-39` 接受并记录 `ctx.no_session`；
  `zig/clients/cli/main.zig:170` 直接进入 ACP，ACP 在
  `zig/clients/acp/acp.zig:301-319` 连接普通 daemon，在 `:369` 创建普通会话。
  ACP 没有读取 no_session，也没有 private-daemon 包装。
  对比 headless 的 `zig/clients/cli/streaming.zig:42-44`、RPC 的 `zig/clients/cli/rpc.zig:169`。
- **影响**：`pylon-agent --no-session acp` 不报错，但不提供用户指定的临时会话行为。
  用户可能误以为聊天不保存。
- **边界说明**：`docs/launch-options.md` 明确将 no-session 描述为 interactive/one-shot，
  没有明确承诺 ACP。因此本项按参数一致性 P2，而不是宣称已证明违反 ACP 隐私契约的 P0。
- **建议**：若支持此组合，复用 private_daemon；否则在 ACP 入口明确拒绝该标志。
- **验证方式 / 置信度**：静态分发路径确认 / 高。

### G-07：Trace 丢掉 branch_summary，时间线及上下文统计均缺失

- **证据**：`zig/clients/trace/trace_history.zig:170-172` 跳过非 event 的 branch_summary；`:324` 也不计入上下文。
  实际写入在 `zig/engine/session/tree.zig:106-110`，实际模型加载在 `zig/engine/session/context_window.zig:141-146`。
- **影响**：带总结切换分支后，viewer 看不到模型收到的总结，historyItems/historyBytes 及下次压缩 contributor 少算。
- **建议**：增加 branch_summary 步骤和字节统计；它是新增上下文，不应当作清空历史的 compaction。
- **验证方式 / 置信度**：Trace 子评审静态链确认 / 高；未实测。

### G-08：Trace 把压缩后全部 retained/native 历史误标成一个 summary

- **证据**：`zig/clients/trace/trace_history.zig:342-343` 清空历史后仅添加 Previous summary；
  `zig/clients/trace/trace_assets/viewer.js:524` 标为 After (summary only)。但
  `zig/engine/session/context_window.zig:254-273` 的 after_bytes 包括 native、summary 与 retained items；
  `zig/engine/agent/compaction.zig:86-102`、`:237-242` 确实保留近期请求/工具步骤。
- **影响**：总 after_bytes 未必错误，但消息数变成1，工具保留内容被归于摘要，summary-only 标签误导诊断。
- **建议**：导出不含敏感正文的 after_items 和分类字节元数据，区分 summary/retained/native。
- **验证方式 / 置信度**：Trace 子评审静态链确认 / 高；未实测。

### G-09：Trace 遗漏 custom message 的实际模型输入

- **证据**：`zig/clients/trace/trace_history.zig:225-250` 没有 session.custom_message 分支，`:324` 不重放它。
  `zig/engine/session/custom.zig:122-142` 的 primary 输入只持久化该事件；
  `zig/engine/session/context_window.zig:120-121` 按此恢复实际上下文。
- **影响**：RPC primary custom action 后只看到 agent 执行，看不到完整原始输入；上下文字节与条目也偏少。
- **建议**：支持 custom message 投影，按 primary/restored/deferred 的真实交付时机计入，不能提前计算未交付内容。
- **验证方式 / 置信度**：Trace 子评审静态链确认 / 高；未实测。

### G-10：Prime steering 一经 native 接收就丢 admissionId，取消和去重失效

- **证据**：`zig/clients/rpc/prime.zig:852-855` 收到 prompt.received 后直接删本地项；
  `zig/clients/rpc/queue.zig:126-136` 建 remote 时只保留 body/images；
  `zig/clients/rpc/prime.zig:464-472`、`:954-957` 的 admission 检查无法再找到原 id。
- **影响**：active turn 中 steer(admissionId="x") 后 cancel_prompt_admission(x,cancelOwned=true)
  返回 unknown，消息仍会执行；再次提交 x 也可绕过去重。
- **建议**：保留 admissionId 到 native 队列/执行状态的关联，消费或终结后才删除；最好由原生协议带该标识。
- **验证方式 / 置信度**：RPC 子评审静态链确认 / 高；未实测。

### G-11：Prime 实时桥接忽略非本连接手动发起的压缩

- **证据**：`zig/clients/rpc/prime.zig:1048-1053` 仅 maintenance.busy 时处理 compact.summary；
  `zig/clients/rpc/messages.zig:227-297` 无该处理；初始化回放却在 `prime.zig:309-310` 处理压缩。
  自动压缩来源为 `zig/engine/agent/loop.zig:818-819`，模型调用来源为 `compaction.zig:51-62`。
- **影响**：自动压缩、compact.run 或其他客户端压缩后，get_messages/get_session_context/export_jsonl
  仍返回旧全文，不含摘要，compactionCount 错误；重连才恢复。
- **建议**：所有 committed compact.summary 在共同事件路径处理；maintenance 仅管理请求回复，避免重复应用摘要。
- **验证方式 / 置信度**：RPC 子评审静态链确认 / 高；未实测。

### G-12：其他客户端切分支时，Prime 把整条回放追加到旧历史

- **证据**：`zig/clients/rpc/prime.zig:1029-1040`、`:1055-1062` 没有 session.attached 重置边界；
  `zig/engine/session/event_log.zig:364-390` 切分支先发布 attached 再重放新路径；
  入口为 `zig/daemon/dispatch_sessions.zig:143-147`。
- **影响**：TUI 与 Prime controller 同挂 root，TUI /tree 后，Prime 将历史 user.message 当新 turn，
  新旧分支混合、助手文本错配，并发布假的 agent lifecycle；导出也受影响。
- **建议**：attached 应进入与 replace 相同的历史重建状态，回放完再恢复 live，不能当普通实时追加。
- **验证方式 / 置信度**：RPC 子评审静态链确认 / 高；未实测。

### G-13：Prime 删除/清空本地队列不释放正文和图片

- **证据**：`zig/clients/rpc/prime.zig:703-708`、`zig/clients/rpc/queue.zig:158-170`、
  `:207-213`、`:300-325` 将 Item 正文/base64 图片放 Session.arena，但清空/删除只去数组引用。
- **影响**：暂停 input 后反复加入大图片再 clear_queue，不产生历史，内存却按累计上传量增长；
  直到 session replace/deinit 才释放，不属于保留 transcript 的必要占用。
- **建议**：队列使用可释放 Item 所有权，或独立 queue arena 并在提交/清空后重建，勿混入长期 history arena。
- **验证方式 / 置信度**：RPC 子评审静态所有权确认 / 高；未实测，按长寿命设计缺陷 P2。

### G-14：Prime execute_bash 流式接口丢掉大输出末尾

- **证据**：`zig/clients/rpc/operations.zig:134-153` 流式分支只发结束状态，`:89-98` 的 end 不带 output。
  `zig/engine/agent/consult_bash.zig:166-175` live delta 只有前50KiB，最终 end.text 才含末尾50KiB/2000行。
- **影响**：大量构建日志后的最终报错不传给 execute_bash 客户端；transient=true 时不能从历史补读。
  非流式分支有 authoritative tail，不存在同样遗漏。
- **建议**：结束事件传递明确替换 preview 的 final tail，或按已有背压机制完整传流。
- **验证方式 / 置信度**：RPC 子评审静态链确认 / 高；未实测。

## P3

### G-05：临时 daemon 启停逻辑重复，选项传播容易分叉

- **证据**：相同的临时目录、socket、spawn、TERM/wait、目录删除流程同时存在于
  `zig/clients/shared/private_daemon.zig:9-30`、
  `zig/clients/cli/streaming.zig:50-70`、`zig/clients/cli/launch.zig:155-177`。
  三处环境处理已不同：shared 写 PYLON_SOCK，headless 不写；TUI 另移除 PYLON_LAUNCH_OPTIONS。
- **影响**：维护新模式时必须记住多套生命周期实现，也容易遗漏某种入口（见 G-04）。
  这不是当前额外确认的进程泄漏。
- **建议**：保留 TUI 特有环境差异，统一底层 Instance 启停，不增加新的恢复/兼容层。
- **验证方式 / 置信度**：静态结构检查 / 高。

## 待确认

- navigation busy 门禁与嵌套 wait 的回复关联线索已撤回正式发现。
  子评审核对有序回复后不能证明最初 UAF 推测，亦未完成运行时交错验证，不计入缺陷。
- 本轮未实测 G-06 至 G-14；它们是并行子评审完整阅读后的静态结论。
  不将这些结论描述为本评审已经独立运行验证。

## 已检查清单

下列“完整阅读”只表示实际阅读范围，不表示每个函数都已实测。

### 本评审完整阅读

- `AGENTS.md`、`README.md`、`zig/clients/cli/README.md`
- `docs/launch-options.md`、`docs/heartbeat.md`
- `zig/clients/cli/`：全部 28 个 Zig 文件，包括
  `main.zig`、`launch.zig`、`streaming.zig`、`streaming_factory.zig`、`factory_runs.zig`、
  `rpc.zig`、`rpc_io.zig`、`commands.zig`、`commands_args.zig`、`session_files.zig`、
  `inspect.zig`、`tasks.zig`、`tasks_parser.zig`、`autonomous.zig`、
  `host.zig`、`host_services.zig`、`incident.zig`、`incident_events.zig`、
  `update.zig`、`embedded.zig`、`embedded_assets.zig`、`help.zig`、
  `manage.zig`、`manage_hooks.zig`、`resource_config.zig`、`provider_login.zig`、
  `memory.zig`、`telemetry.zig`。
- `zig/clients/shared/`：全部 11 个 Zig 文件：`client.zig`、`paths.zig`、
  `private_daemon.zig`、`logs.zig`、`factory.zig`、`session_row.zig`、
  `model_capabilities.zig`、`heartbeat.zig`、`utc.zig`、`update_channel.zig`、`board.zig`。
- `zig/clients/acp/{acp,acp_protocol,acp_tests}.zig`
- `zig/clients/a2a/{daemon,tasks}.zig`
- `zig/clients/rpc/{daemon,stats_rpc,tree_rpc,transport}.zig`
- `zig/clients/trace/trace_improvements.zig`
- `zig/engine/session/{approval_gate,questions}.zig`
- `tests/{launch_options,native-launcher}.test.ts`、`tests/helpers/cli.ts`
- `package.json`

### 并行子评审阅读

- A2A：`zig/clients/a2a/{a2a,config,daemon,http,protocol,server,tasks}.zig` 全文；
  `docs/a2a.md`、`tests/a2a.test.ts`、`zig/README.md`。
- RPC：子评审报告已阅读 `zig/clients/rpc/` 全部 26 个 Zig 文件；
  已回传的五个静态发现收录为 G-10 至 G-14；navigation/UAF 初步推测已撤回。
- Trace：全部8个 Zig 文件：`trace.zig`、`trace_history.zig`、`trace_http.zig`、
  `trace_improvements.zig`、`trace_problems.zig`、`trace_skills.zig`、`trace_spans.zig`、
  `trace_values.zig`；另完整读 `trace_assets/viewer.js`、`viewer.html`。

### 仅定位/支撑片段，不宣称全文阅读

- `zig/core/protocol/{commands,events}.zig`、`zig/daemon/{server,dispatch_sessions}.zig`。
- A2A 子评审核对了 daemon dispatch、agent loop/steering、RLM scheduler、session/image_replay
  等调用链的相关函数；仅用于确认后台任务与根会话交互，不扩大本区域缺陷归属。
