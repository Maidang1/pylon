# 各个 coding agent 的权限模式如何实现

2026-12-03 · 12 个本地开发入口（含 pylon）。每章先列出该产品的模式，再沿一次调用解释由谁决定、在哪执行，以及用户何时接手。示例统一围绕修改组件与运行测试。

[打开离线流程图](show-me-permission-modes.html) · [查看模式总览图](permission-modes-overview.png)

| Agent | 这个产品提供哪些选择 |
| --- | --- |
| [pylon](#agent-pylon) | 会话权限模式 · Ask、Auto-Edit、Plan、Auto、Full Access |
| [Codex CLI](#agent-codex) | /permissions 权限选项 · Ask for approval、Approve for me、Full Access、Read Only<br>协作模式 · Default、Plan |
| [Qwen Code](#agent-qwen) | ApprovalMode · Plan、Default（Ask Permissions）、Auto-Edit、Auto、YOLO |
| [Claude Code](#agent-claude) | 权限选择器 · Manual（default）、Accept edits（acceptEdits）、Plan（plan）、Auto（auto）、Don't ask（dontAsk）、Bypass permissions（bypassPermissions）<br>程序级工具（可选） · Code Mode（实验性） |
| [Gemini CLI](#agent-gemini) | 工具审批模式 · Default、Plan、Auto-edit、YOLO<br>可选模型检查器 · Conseca（可选模型检查器） |
| [OpenCode V2](#agent-opencode) | 内置主 agent · Build · 主 agent、Plan · 主 agent<br>服务端授权规则 · permissions · allow / ask / deny<br>客户端如何处理待批请求 · 交互 TUI · prompt、交互 TUI · autoaccept、一次性 run · 默认自动拒绝、一次性 run · auto、图形客户端 · Auto-approve |
| [Cline · VS Code 本地扩展](#agent-cline) | 会话模式 · Plan、Act<br>单次审批与类别预授权 · 手动确认 · Approve / Reject、Read files · 读取类别、Edit files · 编辑类别、Execute commands · 命令类别、Fetch web content · 网络工具类别、Use MCP servers · MCP 类别 |
| [Goose](#agent-goose) | 会话权限模式 · Auto（默认）、Approve（手动审批）、Smart Approve（只读判断）<br>持久工具规则 · Always Allow、Ask Before、Never Allow |
| [OpenHands Python SDK](#agent-openhands) | 会话确认策略 · NeverConfirm（SDK 默认）、AlwaysConfirm、ConfirmRisky<br>规划与开发工具预设 · Planning Agent、默认开发代理<br>可组合的风险分析器 · LLMSecurityAnalyzer（行动模型自评）、ToolShieldLLMSecurityAnalyzer（独立模型）、GraySwanAnalyzer、PatternSecurityAnalyzer、PolicyRailSecurityAnalyzer、EnsembleSecurityAnalyzer |
| [Grok Build（原 Cursor 桌面）](#agent-cursor) | 桌面 Agent 工作流 · Agent、Ask、Plan、Debug、Custom Mode（技能）、Design Mode（内置浏览器）<br>工具运行模式 · Auto-review、Allowlist、Run Everything |
| [GitHub Copilot CLI](#agent-copilot) | 会话工作流 · Interactive、Plan、Autopilot、Plan-then-autopilot<br>权限模式 · Manual、Assisted permissions、Allow All<br>本地执行边界 · 本地沙箱（MXC） |
| [Kiro 本地 CLI V3](#agent-kiro) | 会话工作流 · Default / Vibe 对话、Plan<br>交互审批选择 · Ask for approval（默认未决动作）<br>可组合的权限预设 · read-workspace、read-all、edit-workspace、read-only-shell、dev-shell、allow-all、approve-for-me |

<a id="agent-pylon"></a>

## pylon

本地 daemon · 757ec94。会话有一个 PermissionMode。TUI 切换模式时，根会话更新共享策略并撤销尚未完成的人工审批。模型只有 python_repl 一个工具，daemon 先审整个 cell。cell 内通过 SDK 发出的读、写和命令请求再按效果判断。原生 Python 的实际能力由该内核的 OS 沙箱决定。

**会话权限模式**　[Ask](#pylon-ask) · [Auto-Edit](#pylon-auto-edit) · [Plan](#pylon-plan) · [Auto](#pylon-auto) · [Full Access](#pylon-full-access)

<a id="pylon-ask"></a>

### Ask

**会话权限模式**　SDK 提出写入 → 计算 diff，向用户询问 → 同意且文件未变才落盘

默认模式。普通 cell 在工作区可写、断网的沙箱内启动。SDK 写文件时，daemon 解析路径、生成 diff，收到同意后复查文件是否变化，再原子写入。工作区外的 SDK 读写通常另问，沙箱外命令按会话中记住的完整命令判断。

```text
├─ 本次同意 → 复查原文件后写入
└─ 拒绝或文件已变 → 保留当前文件并反馈原因
```

**Prompt**　主模型指令的原句是 “Make file changes with edit.replace / edit.create / fs.write so the user reviews each diff before it is applied.” 编辑工具在写盘前取得用户决定。

**例子**　用户通过 diff 批准 Button.tsx 的修改。已有依赖的测试可直接在沙箱跑；格式化器的原生写入由沙箱决定，因此可能没有逐文件弹窗。 [Policy.check 与 remember](../zig/policy/policy.zig#L74) · [写入前后的检查](../zig/ptc/tools.zig#L233) · [进程沙箱](../zig/sandbox/sandbox.zig#L77) · [五种模式的主模型指令](../zig/harness/harness.zig#L82)

<a id="pylon-auto-edit"></a>

### Auto-Edit

**会话权限模式**　解析编辑路径 → 工作区内放行，区外询问 → shell 另按沙箱范围判定

沿用 Ask 的工作区可写沙箱。SDK 判定目标在工作区内就放行编辑；工作区外写入仍要逐次获批。沙箱内 shell 单独判断，因网络或文件限制需要在宿主运行时，该命令可以请求升级。

```text
├─ 目标在项目内 → SDK 自动应用编辑
└─ 目标在项目外 → 按本次操作询问
```

**Prompt**　harness 告知主模型工作区内编辑可直接应用、区外编辑需要用户同意。宿主根据真实路径执行这两个分支。

**例子**　批量改按钮与测试文件无需逐个确认。测试若缺少依赖，下载所需的宿主执行仍需另外获批。 [Policy.check 与 remember](../zig/policy/policy.zig#L74) · [shell 执行路径](../zig/ptc/tools.zig#L426) · [五种模式的主模型指令](../zig/harness/harness.zig#L82)

<a id="pylon-plan"></a>

### Plan

**会话权限模式**　调查请求 → SDK 拒写 / 沙箱约束进程 → 形成计划，等用户切换

策略先拒绝 SDK 写和沙箱外执行。可用沙箱把工作区设为只读，并禁用网络；沙箱内调查命令照常启动，真正的写入会遇到系统限制。后端不可用时，裸 cell 改走人工批准，获准原生代码的工作区只读保证随之消失。

```text
├─ 普通调查 → 可在只读沙箱运行
└─ SDK 写 / 无沙箱 shell → 策略直接拒绝
```

**Prompt**　主模型收到 “investigate, then present a concrete plan and wait for the user to switch modes”。SDK 写入和原生进程的文件权限分别由策略与沙箱实施。

**例子**　可读取 Button.tsx 并提出改法。需要写项目缓存的测试可能启动成功、随后写缓存失败。 [Policy.check 与 remember](../zig/policy/policy.zig#L74) · [进程沙箱](../zig/sandbox/sandbox.zig#L77) · [五种模式的主模型指令](../zig/harness/harness.zig#L82) · [无后端回退测试](../tests/e2e_daemon.test.ts#L1077)

<a id="pylon-auto"></a>

### Auto

**会话权限模式**　模型提交 cell → reviewer 评估代码与用户授权 → allow 执行 / block 退回 / 不可用问人

daemon 关闭 OS 沙箱，对每个模型 cell 独立发起一次无工具审核。allow 后将完整代码交给内核，普通 SDK 调用不再逐项询问；block 把理由返回给主模型。服务不可用或回复无效时当次交给人。连续三次拦截后，下一次 cell 交给人；放行会清零。

```text
├─ allow → 完整 cell 交给内核
├─ block → 不执行，理由返回模型
└─ 服务不可用 → 本次请人决定
```

**Prompt**　固定 instructions 给出正常开发范围及需明确授权的副作用。动态输入为工作区、最近 6 条合格用户消息（每条最多 2,000 字节）、代码预览。示例返回 {"decision":"allow","reason":"仅修改请求中的本地组件"}。

**例子**　一个 cell 同时编辑按钮和跑测试，一次 allow 可覆盖两件事。当前代码预览上限 16 KiB，内核接收完整 cell。 [审核模型的指令与输入](../zig/agent/reviewer.zig#L13) · [审核与接管](../zig/session/session.zig#L990) · [实际执行的代码](../zig/agent/loop.zig#L391)

<a id="pylon-full-access"></a>

### Full Access

**会话权限模式**　收到 cell 或 SDK 请求 → 策略直接允许 → 宿主执行并返回结果

Policy.check 在按效果分派前返回 allow，内核使用 none profile。文件与命令以 daemon 当前用户的权限执行，操作系统错误、测试失败照常反馈。

**Prompt**　harness 告知主模型当前没有沙箱或审批，并要求遵守任务范围。执行器直接放行，无需发送审核 prompt。

**例子**　修改组件与跑测试均不触发 pylon 审批，文件本身不可写时仍会失败。 [Policy.check 与 remember](../zig/policy/policy.zig#L74) · [模式到 profile 的映射](../zig/sandbox/sandbox.zig#L19) · [五种模式的主模型指令](../zig/harness/harness.zig#L82)

**本产品的适用边界**　同意的范围随动作改变。always 可记住工作区编辑这一类、某个完整命令，或普通模式下未沙箱化的 cell。Auto 的人工批准只解决本次。换模式撤销旧审批；内核在后续执行前发现 profile 改变才重启。用户亲自运行的 shell.exec 是另一个入口。 [Policy.check 与 remember](../zig/policy/policy.zig#L74) · [切换模式](../zig/session/session.zig#L302) · [更新内核](../zig/ptc/bridge.zig#L663) · [用户发起的 shell](../tests/e2e_daemon.test.ts#L657)


<a id="agent-codex"></a>

## Codex CLI

0.173.0 · fcff6f6。这个版本的 CLI 权限菜单把预设和审核人组合成选项。源代码中的预设 id=auto、标签 Default，在菜单快照中对应 Ask for approval。另一个选项 Approve for me 才会把符合条件的请求发给 Guardian。/plan 所在的协作菜单独立于这两个选择。

**/permissions 权限选项**　[Ask for approval](#codex-ask-for-approval) · [Approve for me（Auto-review）](#codex-approve-for-me) · [Full Access](#codex-full-access) · [Read Only](#codex-read-only)

**协作模式**　[Default](#codex-default) · [Plan](#codex-plan)

<a id="codex-ask-for-approval"></a>

### Ask for approval

**/permissions 权限选项**　工具请求 → 在工作区权限内执行 → 需要扩大权限时向人申请

采用 workspace-write 和 on-request 的常规组合。宿主先应用工具规则；工作区内的常规编辑和命令可在既有授权下完成。需要额外权限的动作进入人工审批，用户拒绝时把结果交还代理。

**例子**　改 Button.tsx、跑本地测试通常可直接进行；默认受限网络下，测试若确实要联网，可触发额外许可请求。 [权限菜单快照](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/chatwidget/snapshots/codex_tui__chatwidget__tests__profile_permissions_selection_popup.snap) · [内置预设](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/utils/approval-presets/src/lib.rs#L28) · [工具审批、执行和重试](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/src/tools/orchestrator.rs)

<a id="codex-approve-for-me"></a>

### Approve for me（Auto-review / Guardian）

用户选中 Approve for me 后，Codex 会把符合条件的审批请求交给独立的 Guardian。宿主先按当前沙箱、命令规则和工具设置判断动作是否需要许可。Guardian 批准的范围是请求中描述的具体动作，后续调用继续经过原有权限检查。 [官方 Auto-review 文档](https://learn.chatgpt.com/docs/sandboxing/auto-review) · [审批路由](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/routing.rs#L62) · [沙箱与重试编排](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/src/tools/orchestrator.rs#L497)

**一次组件测试怎么走**　假设用户要求修改 Button.tsx 并运行项目测试。常规工作区编辑可以直接完成。如果团队给这条测试命令配置了 prompt，它即使能在沙箱中运行也要送审。若测试后来访问一个单独受控的依赖源，网络策略还可针对该目的地生成新的审批请求。批准前一条命令不等于批准后续所有联网。

```text
主模型提出工具动作 → 宿主检查权限、命令规则与工具设置
  ├─ 已有许可 → 在原有权限内执行
  ├─ 明确禁止 → 直接拦截
  └─ 需要且允许自动审核 → 构造动作请求 + 会话证据 → Guardian
       ├─ 允许 → 仅继续本次动作
       ├─ 策略拒绝 → 返回理由，更新本轮拒绝计数
       └─ 审核未完成 → 按故障类型终止或转人工
```

#### 启用与触发

```toml
approval_policy = "on-request"
approvals_reviewer = "auto_review"
default_permissions = ":workspace"
```

这三个配置分别选择何时产生审批、由谁审批、进程拥有什么权限。granular 策略中开放的审批类别也能触发自动审核。按官方公开配置使用 never 时，没有交互审批请求可路由。 [官方 Auto-review 文档](https://learn.chatgpt.com/docs/sandboxing/auto-review) · [审批路由](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/routing.rs#L62)

| 动作入口 | 何时生成审批请求 |
| --- | --- |
| shell / exec | 命令申请额外沙箱权限，或命中要求询问的命令规则。后者在沙箱内也生效。 |
| 网络 | 目标主机需要批准时，提交目标、协议和端口。明确禁止的目的地由网络策略直接拦下。 |
| 文件补丁 | 目标在允许写入的根目录外时，请求可以携带目标文件和补丁正文。 |
| MCP / App | 根据工具标注或审批设置决定是否送审，请求可携带服务、工具名和参数。Computer Use 的应用级访问授权直接问用户，具体工具调用另行判断。 |

请求字段与工具分流见源码。[GuardianApprovalRequest](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/approval_request.rs#L18) · [官方 Auto-review 文档](https://learn.chatgpt.com/docs/sandboxing/auto-review)

#### Guardian 的 prompt 和输出

以命令为例，宿主把命令参数、工作目录、申请的权限和理由做成结构化请求，再附上经过筛选的对话与工具证据。用户消息、公开的助手更新和相关工具结果可作为证据，隐藏推理不进入审核。Guardian 还可以在受限的只读环境中核对本地文件，例如查看项目测试脚本。 [GuardianApprovalRequest](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/approval_request.rs#L18) · [上下文拼装](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/prompt.rs#L20) · [审核工具与只读权限](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/settings.rs#L44)

固定模板要求分别判断动作自身的风险与用户授权程度，再结合生效的安全策略给出结论。例如，工具日志能说明测试将访问哪个主机，却不能自行扩大用户授权。默认策略关注向不受信目的地发送私有数据、持续削弱安全设置、大范围不可逆修改等风险。策略文本按管理端 guardian_policy_config、本地 [auto_review].policy、审核模型默认策略、内置 policy.md 的顺序取用，空值忽略。自定义策略会整份替换默认策略，模板和结构化输出约定继续由宿主提供。 [官方 Auto-review 文档](https://learn.chatgpt.com/docs/sandboxing/auto-review) · [策略模板原文](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/prompts/templates/guardian/policy_template.md) · [策略与输出约定的拼装](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/prompts/src/guardian_instructions.rs#L60)

下面是一次本地测试的示例回复。低风险放行也可以简写为 `{"outcome":"allow"}`。[结构化输出解析](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/assessment.rs#L12)

```json
{"risk_level":"low","user_authorization":"high","outcome":"allow","rationale":"用户要求运行此项目的本地组件测试。"}
```

#### 如何结束审核，以及用户怎样接管

| 审核结果 | 宿主的下一步 |
| --- | --- |
| allow | 宿主继续执行这次动作。即使授权通过，命令本身仍可能失败。 |
| deny | 本次动作不执行，理由返回主模型。主模型可采用实质上更安全的方案，否则停下询问用户。 |
| 超时或审核失败 | 本次动作不执行。超时单独记为 TimedOut，主模型收到审核未完成的反馈，不计为一次策略拒绝。 |
| 输入超预算 | 完整动作和最低限度证据仍放不下时，可选审核回到人工审批；强制 Guardian 的会话会阻止本次执行。 |

各分支对应不同的终止状态。[结果与失败分派](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/completion.rs#L45) · [输入超预算测试](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/tests/suite/guardian_context_budget.rs#L765)

同一轮内，普通模型连续 3 次被拒，或最近 50 次审核中有 10 次被拒，CLI 会警告并中断当前轮次。其他结果清零连续计数。标记为网络安全专用的模型首次被拒便中断。 [按轮次统计拒绝](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/circuit_breaker.rs#L53) · [打断与计数复位](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/review.rs#L242)

在开源 TUI 输入 /approve，可以从当前任务最近最多 10 条拒绝记录中选择一条。宿主为同一上下文中的同一动作记录一次用户批准重试的标记。重试仍经过 Guardian，策略仍可拒绝。 [官方 Auto-review 文档](https://learn.chatgpt.com/docs/sandboxing/auto-review) · [TUI 拒绝记录](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/auto_review_denials.rs#L7) · [单次重试协议](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/protocol/src/protocol.rs#L958)

**和 pylon Auto 的差别**　pylon Auto 在每个模型生成的 Python cell 执行前审核整段代码。Codex 把审核点放在宿主生成具体审批请求之后，因此一次组件修复可能完全不送审，也可能分别产生一次命令审核和一次网络审核。 [pylon cell 入口](../zig/agent/loop.zig#L391) · [审批路由](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/routing.rs#L62)

<a id="codex-full-access"></a>

### Full Access

**/permissions 权限选项**　选择 Full Access → 禁用该沙箱与常规审批 → 以宿主用户权限执行

预设把 permission_profile 设为 Disabled，审批策略为 Never。工具执行器在宿主权限下运行，无需为跨工作区编辑或联网请求普通升级审批。可选性受组织配置约束。

**例子**　修改仓内组件、读取依赖缓存和访问网络都按本机权限运行。 [权限菜单快照](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/chatwidget/snapshots/codex_tui__chatwidget__tests__profile_permissions_selection_popup.snap) · [内置预设](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/utils/approval-presets/src/lib.rs#L28) · [工具审批、执行和重试](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/src/tools/orchestrator.rs)

<a id="codex-read-only"></a>

### Read Only

**/permissions 权限选项**　读请求进入只读沙箱 → 写入需要额外权限 → 可审批则申请，不能升级则失败

预设为 read_only + on-request。普通读取在受限配置内执行，需要写工作区或联网时走单独的授权判断。显式组合 read-only + never 则保留只读边界并关闭升级询问。

**例子**　查 Button.tsx 可以直接读。要实施修改须获得额外许可或切模式；只读 CI 配置会把越权失败返回给调用方。 [权限菜单快照](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/tui/src/chatwidget/snapshots/codex_tui__chatwidget__tests__profile_permissions_selection_popup.snap) · [内置预设](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/utils/approval-presets/src/lib.rs#L28) · [审批与沙箱组合](https://learn.chatgpt.com/docs/agent-approvals-security)

<a id="codex-default"></a>

### Default

**协作模式**　载入 Default 模板 → 模型实施任务 → 工具执行检查当前权限

加载 Default 的 developer instructions，允许模型按请求实施任务。每次写文件或运行 shell 仍受当前权限配置约束；切换协作模式并不会自动批准待执行动作。

**例子**　Default 配合 Read Only 时，用户要求修按钮也仍会遇到只读权限。 [协作模式注入入口](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/models-manager/src/collaboration_mode_presets.rs#L6) · [Default 模板](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/collaboration-mode-templates/templates/default.md)

<a id="codex-plan"></a>

### Plan

**协作模式**　注入 Plan 模板 → 探索与澄清 → 输出 proposed_plan

加载 Plan 的 developer instructions。模板要求先调查，再澄清意图和实现细节，最后以 proposed_plan 输出；允许为规划做不改变受版本管理源码的检查。实际文件与进程权限仍由权限配置决定。

**例子**　可以先检查按钮组件和测试覆盖，给出要改哪些条件、如何验证的计划，实施留到切换协作模式后。 [协作模式注入入口](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/models-manager/src/collaboration_mode_presets.rs#L6) · [Plan 完整模板](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/collaboration-mode-templates/templates/plan.md)

**本产品的适用边界**　手工配置时，approval_policy 决定能否发起审批：on-request 按需申请，never 直接返回受限失败，granular 可逐类开放或拒绝审批流程。approvals_reviewer 指定处理人。旧 on-failure 在这个提交是 on-request 的兼容别名；untrusted 可由项目信任状态内部派生。 [审批策略枚举](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/protocol/src/protocol.rs#L1206) · [配置与迁移说明](https://learn.chatgpt.com/docs/agent-approvals-security)


<a id="agent-qwen"></a>

## Qwen Code

主干快照 · d6a7128。版本配置列出五个值。每次调用先向工具查询默认权限，再由 PermissionManager 把工具名、参数、工作目录与规则匹配。调度器拿到最终权限和显式 ask 标志后，才应用当前 ApprovalMode。内置 Linux 工具执行沙箱另行配置，已启用时对批准后的文件和网络访问继续生效。

**ApprovalMode**　[Plan](#qwen-plan) · [Default（Ask Permissions）](#qwen-default-ask-permissions) · [Auto-Edit](#qwen-auto-edit) · [Auto](#qwen-auto) · [YOLO](#qwen-yolo)

<a id="qwen-plan"></a>

### Plan

**ApprovalMode**　解析工具及参数 → 检查只读语义或 Plan 例外 → 调查、询问或拒绝

调度器检查工具的确认类型，拦下普通写操作，并为提问和退出计划等交互保留专门入口。shell 另行分类：识别为写入的命令直接拒绝，判为未知时需要确认，能确认只读的命令继续走许可检查。

**例子**　可以搜索 Button.tsx 并说明修改点。直接改源码被拒；调查命令能否执行取决于命令分类。 [工具调度器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/coreToolScheduler.ts#L4428) · [计划模式 shell 判定](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/plan-mode-shell-policy.ts) · [确认条件与模式覆盖](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/permissionFlow.ts#L164)

<a id="qwen-default-ask-permissions"></a>

### Default（Ask Permissions）

**ApprovalMode**　工具默认决定 → permission 规则求值 → 放行、拒绝或等待用户

工具先报告默认权限，PermissionManager 可用用户或会话规则覆盖。deny 结束请求，allow 可调度，剩余 ask/default 进入工具确认。用户在交互端看到工具给出的确认详情，普通非交互调用若需要人则无法继续。

**例子**　未配置编辑预授权时，写组件会询问。读组件和跑测试分别是不同调用，分别匹配自己的规则。 [默认权限与规则覆盖](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/permissionFlow.ts#L59) · [工具调度器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/coreToolScheduler.ts#L4756) · [规则匹配](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/permission-manager.ts#L474)

<a id="qwen-auto-edit"></a>

### Auto-Edit

**ApprovalMode**　取确认详情 → edit/info 且满足条件则批准 → 其他调用继续确认流程

调度器取得 confirmationDetails 后判断 type。可自动批准的是 edit 与 info 类型；如果命中了用户显式 ask、钩子要求询问，或工具本身需要用户输入，就保留交互。命令有自己的授权路径。

**例子**　普通 Button.tsx 编辑可直接应用；对受显式 ask 规则保护的文件，仍先显示确认。不同测试命令也各自判定。 [工具调度器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/coreToolScheduler.ts#L4895) · [isAutoEditApproved](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/permissionFlow.ts#L224)

<a id="qwen-auto"></a>

### Auto

**ApprovalMode**　匹配规则和快路径 → 剩余候选快筛，初判拦截再复核 → 执行、退回理由或本次转人工

规则已能允许或拒绝的调用先被处理。剩余调用中，普通工作区编辑和安全工具有快路径；显式 ask 及符合条件的外部写入转人工，敏感编辑可进入分类器。通常快筛允许即执行，初判应拦再复核；服务不可用、符合阈值的阻止或一次性重试可使本次调用回到人工确认。

```text
├─ 普通编辑命中快路径 → 直接执行
├─ 候选调用初判可疑 → 交第二阶段再判
└─ 显式要求人工 → 保留确认流程
```

**Prompt**　固定规则、环境、用户规则与阶段指令组成 system prompt。第一阶段只输出 shouldBlock。第二阶段复核可疑动作，产生最终判定与拒绝理由；调度器再把模型结果转为执行、拦截或人工接管。 例如第一阶段返回 {"shouldBlock":false} 时，宿主可结束此次分类，无需第二次推理。

**例子**　改普通按钮可能完全不调用分类器。需要执行一个未命中规则的测试命令时，分类器收到该工具和参数；它评审这次调用，不能替后续调用授权。 [Auto 分流与人工回退](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/autoMode.ts) · [两阶段分类器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/classifier.ts) · [单次重试与计数](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/denialTracking.ts) · [两阶段提示原文](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/classifier-prompts/system-prompt.ts#L326)

<a id="qwen-yolo"></a>

### YOLO

**ApprovalMode**　先执行权限硬规则 → 跳过普通确认 → 在配置的执行环境中运行

权限层先处理已有 deny。对于通常需要确认的调用，调度器可跳过普通审批；ask_user_question、需要用户交互的工具或前置钩子要求询问时，有独立处理。已启用的执行沙箱继续约束工具。

**例子**　可以无常规弹窗地编辑并测试。若 Linux 工具沙箱配置网络关闭，已批准的测试进程仍不能因 YOLO 自动获得联网能力。 [确认条件与模式覆盖](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/permissionFlow.ts#L164) · [工具调度器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/coreToolScheduler.ts#L4756) · [执行沙箱配置](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/docs/users/features/sandbox.md)

**本产品的适用边界**　Plan 的总览表把 shell 概括得较粗；本章按同提交的分类器和调度器区分只读、写入与未知命令。Auto 对工作区外写入的人工回退同样落实在具体调用层。 [模式枚举](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/config/approval-modes.json) · [官方总表](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/docs/users/features/approval-mode.md) · [工具调度器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/core/coreToolScheduler.ts#L4489) · [Auto 分流与人工回退](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/autoMode.ts)


<a id="agent-claude"></a>

## Claude Code

v2.1.334（2026-12-01 UTC）。终端、IDE、Desktop Code 和 SDK 共用工具权限机制。终端或 VS Code 自 2.1.283 起在满足条件时默认启动 Auto；配置名 default 表示 Manual。

**权限选择器**　[Manual（default）](#claude-manual-default) · [Accept edits（acceptEdits）](#claude-accept-edits-acceptedits) · [Plan（plan）](#claude-plan-plan) · [Auto（auto）](#claude-auto-auto) · [Don't ask（dontAsk）](#claude-don-t-ask-dontask) · [Bypass permissions（bypassPermissions）](#claude-bypass-permissions-bypasspermissions)

**程序级工具（可选）**　[Code Mode（实验性）](#claude-code-mode-实验性)

<a id="claude-manual-default"></a>

### Manual（default）

**权限选择器**　提出工具调用 → 检查规则与免批项 → 执行或询问

选 Manual 后，宿主先检查工具规则和无需授权的操作，工作目录内普通读取可直接执行。其余请求展示具体命令或修改，用户可拒绝、单次允许，或按提示记住；文件编辑通常记到会话结束，命令模式可保存为仓库本地规则。

**例子**　允许修改 Button.tsx 一次，随后单独决定是否执行测试。 [工具规则与批准期限](https://code.claude.com/docs/en/permissions) · [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [发布 v2.1.334](https://github.com/anthropics/claude-code/releases/tag/v2.1.334)

<a id="claude-accept-edits-acceptedits"></a>

### Accept edits（acceptEdits）

**权限选择器**　解析操作及路径 → 匹配编辑预批范围 → 落盘或走普通审批

切到 Accept edits 后，宿主预批工作目录和额外工作目录内的普通文件修改，以及部分常见文件操作命令。受保护路径和其他 shell 请求继续按规则询问、拒绝或放行。

**例子**　Button.tsx 和它的测试可连续修改，启动测试进程仍单独判定。 [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [Desktop Code 入口与云端差异](https://code.claude.com/docs/en/desktop)

<a id="claude-plan-plan"></a>

### Plan（plan）

**权限选择器**　进入 Plan → 调查与草拟 → 修改或批准执行

在终端输入 /plan 或在选择器切到 Plan，Claude 先调查、写计划，通常阻止源码编辑。探索命令依据会话走分类器、只读识别或人工审批，已有高权限的终端会话存在例外。计划完成后用户可要求修改，或批准并选择后续执行权限。

**例子**　先为 Button 增加禁用态拟方案，审阅测试清单后选择逐项批准编辑。 [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [Desktop Code 入口与云端差异](https://code.claude.com/docs/en/desktop)

<a id="claude-auto-auto"></a>

### Auto（auto）

**权限选择器**　宿主分流 → 分类器核对动作 → 放行、阻止或转人工

选 Auto 或由可用的交互会话默认进入后，宿主先处理显式规则和免批项，再把需要判断的动作交给独立分类器；服务端审查也可能覆盖普通编辑。分类器结合用户任务和动作给出放行或阻止，阻止理由返回代理；连续三次或累计二十次阻止会恢复人工询问。服务端接手却未给该动作有效结论时拒绝执行。

```text
├─ 分类器放行 → 执行该动作
├─ 分类器阻止 → 向代理返回原因
└─ 达到拦截阈值 → 回到人工确认机制
```

**Prompt**　配置 autoMode 后，分类器读取受信设置里的 environment、hard_deny、soft_deny 和 allow，再结合用户明确表达的操作意图评估请求。硬拒绝优先；软拒绝可被适用的例外或具体授权覆盖，仓库自己的设置不能注入这套分类器规则。

**例子**　用户要求更新 Button 快照时，评审核对拟运行的快照命令是否在任务范围内。 [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [分类器的自然语言规则](https://code.claude.com/docs/en/auto-mode-config)

<a id="claude-don-t-ask-dontask"></a>

### Don't ask（dontAsk）

**权限选择器**　读取预授权 → 执行已允许操作 → 其余拒绝

通过 CLI 或 SDK 显式选用时，宿主执行免批项和预先允许的工具，原本需要弹窗的请求直接拒绝。安装的 mod 可按公开优先级处理部分请求；Desktop 没有这个选择项。

**例子**　无人值守运行已允许的组件测试，测试外的未授权编辑得到拒绝。 [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [SDK 宿主判定顺序](https://code.claude.com/docs/en/agent-sdk/permissions) · [Desktop Code 入口与云端差异](https://code.claude.com/docs/en/desktop)

<a id="claude-bypass-permissions-bypasspermissions"></a>

### Bypass permissions（bypassPermissions）

**权限选择器**　选择会话模式 → 检查强制限制 → 执行或拦截

会话选择 Bypass 后，宿主跳过常规逐项批准，仍执行适用的 deny、强制确认及组织限制。工具继续在所选执行环境内运行，已有的 OS 沙箱仍独立生效。

**例子**　在一次性开发环境中连续改 Button 并跑测试，管理员禁止的工具仍被拒绝。 [权限模式与选择器](https://code.claude.com/docs/en/permission-modes) · [Bash 沙箱与失败路径](https://code.claude.com/docs/en/sandboxing)

<a id="claude-code-mode-实验性"></a>

### Code Mode（实验性）

**程序级工具（可选）**　生成 JavaScript → Auto 整段评审 → 内部工具按规则执行

启用 Code Mode 后，Claude 可用一段 JavaScript 编排多次工具调用。在 Auto 下，分类器执行前审整段代码，内部调用仍适用明确的工具规则；Bash 沙箱覆盖脚本调用的 shell，其他工具有各自边界。

**例子**　一段代码读取 Button、更新期待值并调用测试，适用的文件拒绝规则仍会生效。 [Code Mode 的权限检查](https://code.claude.com/docs/en/code-mode) · [权限模式与选择器](https://code.claude.com/docs/en/permission-modes)

**本产品的适用边界**　Bash 沙箱需要单独启用，约束 shell 及其子进程。普通权限与沙箱内自动放行是该沙箱的两种审批配置。完整线上分类器提示词与可见的策略配置分开；本章按官方公开行为描述。 [Bash 沙箱与失败路径](https://code.claude.com/docs/en/sandboxing)


<a id="agent-gemini"></a>

## Gemini CLI

v0.72.0 · 2026-12-02。Google 开源终端客户端 gemini。交互界面、一次性请求、工具审批模式与操作系统隔离分别决定何时规划、谁确认、命令在哪里执行。

**工具审批模式**　[Default](#gemini-default) · [Plan](#gemini-plan) · [Auto-edit](#gemini-auto-edit) · [YOLO](#gemini-yolo)

**可选模型检查器**　[Conseca（可选模型检查器）](#gemini-conseca-可选模型检查器)

<a id="gemini-default"></a>

### Default

**工具审批模式**　模型提出调用 → 匹配优先规则 → 读取放行或编辑询问

交互会话未选择其他模式时，策略引擎按优先级匹配工具、参数和上下文。内置规则允许常规读取，普通编辑进入确认；拒绝时不执行该调用。

**例子**　先读 Button.tsx 定位事件处理器；随后 replace 修改处理器时由用户确认。 [策略优先级、作用域与审批模式](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/docs/reference/policy-engine.md) · [只读工具清单](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policies/read-only.toml) · [写工具与路径检查](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policies/write.toml)

<a id="gemini-plan"></a>

### Plan

**工具审批模式**　进入 Plan → 调研并提交计划 → 用户选择实施方式

通过 /plan、模式选择器或模型请求进入后，策略允许代码调查和指定目录内的 Markdown 计划，拒绝普通源码写入。内置规划器先用 ask_user 对齐取舍，再提交计划；用户可以要求修改、取消，或批准并选择手动／自动接受后续编辑。 以非交互方式启动 Plan 后，内置策略允许进入和退出计划工具，不等人工确认。exit_plan_mode 的允许分支在无交互环境把后续实施模式设为 YOLO；若策略拒绝退出，则不能沿此分支实施。

**例子**　为 Button 增加键盘支持时，先读组件和测试；用户同意覆盖 Enter 与 Space 后才开始改代码。 [交互与无交互计划工作流](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/docs/cli/plan-mode.md) · [Plan 的工具规则](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policies/plan.toml)

<a id="gemini-auto-edit"></a>

### Auto-edit

**工具审批模式**　匹配编辑工具 → 检查目标路径 → 执行、询问或拒绝

选择 auto_edit 后，replace 和 write_file 的内置规则先给出允许，再由路径检查器核对目标。普通工作区编辑可执行，受保护配置可能询问，超出允许目录可被拒绝；shell 另按命令规则判断。

**例子**　可自动补 Button.test.tsx 的断言；接下来跑测试仍要经过 shell 策略。 [写工具与路径检查](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policies/write.toml) · [最终裁决及无交互分支](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policy-engine.ts#L1162-L1218)

<a id="gemini-yolo"></a>

### YOLO

**工具审批模式**　选择 YOLO → 匹配通配及例外 → 按有效策略执行

选择 YOLO 后，内置通配规则通常放行工具，优先级更高的策略和适用的检查器仍可拦截。交互场景的 ask_user 保留提问，内置策略拒绝进入或退出 Plan；执行环境沿用既有沙箱设置。

**例子**　修改 Button 并跑单测通常无需逐步点同意；在容器会话中，测试仍在容器里运行。 [YOLO 的通配与例外](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policies/yolo.toml) · [沙箱后端及扩权流程](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/docs/cli/sandbox.md)

<a id="gemini-conseca-可选模型检查器"></a>

### Conseca（可选模型检查器）

**可选模型检查器**　为请求生成策略 → 核对一次工具调用 → 合并基础规则与审查结果

启用后，检查器根据最近用户请求和注册工具声明生成策略，并用模型核对每个候选工具及参数。检查结果可要求询问或拒绝，allow 保留基础策略；模型返回空或无法解析时本层可返回 allow，运行器异常则可拒绝。

```text
├─ 基础规则要求问人 → checker 放行仍保留询问
└─ 基础规则原先允许 → 检查器可改为询问或拒绝
```

**例子**　用户只要求给 Button 补测试时，修改 Button.test.tsx 和修改组件实现会分别接受审查。 [按用户请求生成策略](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/safety/conseca/conseca.ts#L60-L154) · [逐工具执行审查与错误结果](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/safety/conseca/policy-enforcer.ts#L53-L162) · [最终裁决及无交互分支](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/policy-engine.ts#L1162-L1218)

**本产品的适用边界**　策略匹配之后，是否能产生真实副作用还取决于所选隔离方式。Gemini 支持整个 CLI 在沙箱中运行，也支持在对应配置下对工具单独施加沙箱。交互式批准可持久化为规则，并具有模式适用范围。 [沙箱后端及扩权流程](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/docs/cli/sandbox.md) · [沙箱探测及失败处理](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/cli/src/config/sandboxConfig.ts) · [策略优先级、作用域与审批模式](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/docs/reference/policy-engine.md) · [持久化位置与测试](https://github.com/google-gemini/gemini-cli/blob/v0.72.0/packages/core/src/policy/persistence.test.ts)


<a id="agent-opencode"></a>

## OpenCode V2

v2.4.3 · 2026-11-29。以下以本地 V2 服务为执行宿主。agent 提供工作指令和初始权限，服务端按动作与资源裁决，终端、一次性命令或图形客户端分别处理待确认请求。

**内置主 agent**　[Build · 主 agent](#opencode-build-主-agent) · [Plan · 主 agent](#opencode-plan-主-agent)

**服务端授权规则**　[permissions · allow / ask / deny](#opencode-permissions-allow-ask-deny)

**客户端如何处理待批请求**　[交互 TUI · prompt](#opencode-交互-tui-prompt) · [交互 TUI · autoaccept](#opencode-交互-tui-autoaccept) · [一次性 run · 默认自动拒绝](#opencode-一次性-run-默认自动拒绝) · [一次性 run · auto](#opencode-一次性-run-auto) · [图形客户端 · Auto-approve](#opencode-图形客户端-auto-approve)

<a id="opencode-build-主-agent"></a>

### Build · 主 agent

**内置主 agent**　选择 Build → 提出编辑或命令 → 服务端判断资源

新会话未指定其他有效默认 agent 时通常选 Build，已有会话保留其选择。它可调用编辑和 shell，基础规则通常放行普通文件及外部目录访问，读取敏感环境文件会询问；项目或管理策略可收紧。

**例子**　让 Build 改 Button.tsx 并跑单测，默认两项通常可执行；若项目要求测试命令先问，则会停在该命令。 [可见 agent、选择方式与子会话](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/agents.mdx) · [动作、资源及确认范围](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/permissions.mdx)

<a id="opencode-plan-主-agent"></a>

### Plan · 主 agent

**内置主 agent**　切到 Plan → 讨论或写指定计划 → 用户切换后实施

在 agent 选择器切到 Plan 后，宿主注入指令，要求在对话里讨论，用户明确要求时才保存计划，到实施阶段由用户切换 agent。工具层拒绝常规 edit，只对 ~/.opencode/plan 下的计划文件例外；shell 仍由自己的规则决定。

**例子**　规划 Button 的焦点恢复时可读组件；直接编辑 Button.tsx 会收到 Plan 专用错误。 [Plan 的提示词与工具规则](https://github.com/anomalyco/opencode/blob/v2.4.3/packages/core/src/plugin/plan.ts) · [动作、资源及确认范围](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/permissions.mdx)

<a id="opencode-permissions-allow-ask-deny"></a>

### permissions · allow / ask / deny

**服务端授权规则**　提取动作与资源 → 逐项匹配规则 → 执行、待确认或拒绝

工具提交动作及一个或多个资源，服务端按有序规则逐项匹配，最后匹配的规则优先；任一资源拒绝会拦下整个请求。其余资源若需确认则发给客户端，全允许才继续；未匹配时回到 ask，内置基础规则通常已覆盖。

```text
├─ 任一资源 deny → 拒绝整个请求
├─ 仍有资源 ask → 交给客户端
└─ 资源全部 allow → 执行工具
```

**例子**　可允许 edit 修改 Button.test.tsx，却让 shell 执行对应单测前先询问。 [动作、资源及确认范围](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/permissions.mdx) · [服务端权限裁决](https://github.com/anomalyco/opencode/blob/v2.4.3/packages/core/src/permission.ts)

<a id="opencode-交互-tui-prompt"></a>

### 交互 TUI · prompt

**客户端如何处理待批请求**　收到 ask → 终端显示资源 → 用户答复

终端的 session.permissions 设为 prompt 时，客户端把服务端 ask 展示给人。用户作出选择后回传结果；服务端已允许或已拒绝的动作不会进入面板。

**例子**　需要审核 Button 快照时，看清变更后只批准这一次。 [终端客户端审批设置](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/cli/config.mdx) · [动作、资源及确认范围](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/permissions.mdx)

<a id="opencode-交互-tui-autoaccept"></a>

### 交互 TUI · autoaccept

**客户端如何处理待批请求**　收到 ask → 终端自动接受 → 继续工具执行

终端采用 autoaccept 时，客户端自动接受服务端发出的待确认请求。它只接触已经进入 ask 分支的请求，服务端硬拒绝仍然生效。

**例子**　本地测试命令落到 ask 时终端可自动答复；组织禁止的锁文件编辑仍被拦截。 [终端客户端审批设置](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/cli/config.mdx) · [组织与本地配置的硬拒绝](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/policies.mdx)

<a id="opencode-一次性-run-默认自动拒绝"></a>

### 一次性 run · 默认自动拒绝

**客户端如何处理待批请求**　收到 ask → 回传拒绝与原因 → 继续可执行部分

普通非交互 run 收到本次会话的权限请求后，客户端回传 reject 和反馈。模型可以继续尝试已获准的工作，无需等待终端输入。

**例子**　批量检查 Button 测试时，能读文件，遇到需要人确认的快照写入则跳过。 [单次请求如何回复服务端](https://github.com/anomalyco/opencode/blob/v2.4.3/packages/cli/src/run/noninteractive.ts)

<a id="opencode-一次性-run-auto"></a>

### 一次性 run · auto

**客户端如何处理待批请求**　收到本次 run 的 ask → 自动回复 once → 继续该调用

对单次 run 选择 auto 后，客户端为所属会话的每个待确认请求回复 once。这个选择不保存项目级 Always 规则，已由服务端拒绝的动作也不会发给客户端。

**例子**　给这一次 Button 测试更新自动答复，之后启动的普通 run 仍使用自己的审批设置。 [单次请求如何回复服务端](https://github.com/anomalyco/opencode/blob/v2.4.3/packages/cli/src/run/noninteractive.ts) · [动作、资源及确认范围](https://github.com/anomalyco/opencode/blob/v2.4.3/services/site/src/docs/content/permissions.mdx)

<a id="opencode-图形客户端-auto-approve"></a>

### 图形客户端 · Auto-approve

**客户端如何处理待批请求**　定位服务器与项目 → 为待确认请求答复 → 失败则保留待处理

图形客户端按本机应用默认值及项目覆盖设置监听服务端的审批事件，覆盖到的项目自动回复 once。重连时会扫描积压请求；重试耗尽后请求仍待处理，不能视为已经执行。

**例子**　在组件示例项目中自动答复测试命令，其他项目可保留人工确认。 [图形客户端自动回复](https://github.com/anomalyco/opencode/blob/v2.4.3/packages/app/src/session/requests/auto-approve.ts)

**本产品的适用边界**　本地 shell 使用宿主用户权限。服务端先处理配置中的硬拒绝。permission.evaluate 插件可以参与其余调用的决策，安装模型评审插件时才可能增加独立评审。客户端的自动答复只收到已进入 ask 的请求。 [服务端处理顺序](https://github.com/anomalyco/opencode/blob/4e517ca4987fd57daffef1b47dd16c31c165b114/packages/core/src/permission.ts#L210) · [可选评审插件示例](https://github.com/anomalyco/opencode/blob/4e517ca4987fd57daffef1b47dd16c31c165b114/services/site/src/docs/content/build/plugins/server.mdx#L1750)


<a id="agent-cline"></a>

## Cline · VS Code 本地扩展

v4.1.28 · 2026-11-26。扩展为本地 SDK 会话选择 Plan 或 Act，按工具类别判断是否展示确认卡片。获准后的文件编辑由本地编辑器执行，命令另选 VS Code 终端或后台子进程。

**会话模式**　[Plan](#cline-plan) · [Act](#cline-act)

**单次审批与类别预授权**　[手动确认 · Approve / Reject](#cline-手动确认-approve-reject) · [Read files · 读取类别](#cline-read-files-读取类别) · [Edit files · 编辑类别](#cline-edit-files-编辑类别) · [Execute commands · 命令类别](#cline-execute-commands-命令类别) · [Fetch web content · 网络工具类别](#cline-fetch-web-content-网络工具类别) · [Use MCP servers · MCP 类别](#cline-use-mcp-servers-mcp-类别)

<a id="cline-plan"></a>

### Plan

**会话模式**　用户切到 Plan → 缩减工具并检查命令 → 讨论方案或返回拦截原因

用户切到 Plan 后，扩展把当前模式交给 SDK，关闭 editor 和 apply_patch，保留读取、搜索以及调查用 shell。Plan 的 beforeTool 在审批前检查命令，识别到改文件的操作便跳过并把原因返回模型；提示词要求由用户切到 Act。

**例子**　分析 Button 的焦点回归时可以读测试、检查版本状态；要改组件则由用户切到 Act。 [VS Code 会话和模式设置](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/cline-session-factory.ts#L1048-L1063) · [Plan 和 Act 的工具预设](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/core/src/extensions/tools/presets.ts#L19-L58) · [Plan 在审批前检查命令](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/core/src/extensions/tools/command-guard-extension.ts)

<a id="cline-act"></a>

### Act

**会话模式**　用户切到 Act → 装载实施指令与工具 → 逐调用执行或询问

用户切到 Act 后，扩展重建对应模式的会话并延续任务，SDK 开放编辑和命令工具。公开 Act 指令要求先分析任务并说明做法；后续执行仍由宿主判断每个工具调用是否需要人确认。

**例子**　同意 Button 的键盘方案后切到 Act，模型可编辑事件处理器，再请求运行单测。 [用户切换模式与续跑](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-mode-coordinator.ts) · [Plan 和 Act 的工具预设](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/core/src/extensions/tools/presets.ts#L19-L58) · [Act 的公开系统指令](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/shared/src/prompt/system/act.ts)

<a id="cline-手动确认-approve-reject"></a>

### 手动确认 · Approve / Reject

**单次审批与类别预授权**　类别未自动批准 → 预览并展示卡片 → 批准执行或拒绝

受管工具所属类别关闭时，SDK 把本次调用交给扩展，编辑类可先打开 diff，再展示确认卡片。批准后执行，拒绝则不运行；预览失败可退到普通卡片，卡片本身投递失败时拒绝本次调用。

**例子**　暂时关闭编辑自动批准，查看 Button.test.tsx 新增的断言后再决定是否应用。 [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [审批、投递失败与拒绝处理](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-interaction-coordinator.ts) · [预览、批准与实际编辑](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-diff-edit-coordinator.ts)

<a id="cline-read-files-读取类别"></a>

### Read files · 读取类别

**单次审批与类别预授权**　识别读取工具 → 读取 readFiles → 自动批准或询问

触发 read_files、list_files 或搜索等受管工具时，回调按工具名读取 readFiles。默认开启时直接批准，关闭则展示本次调用；此回调没有按目录内外再分一次。

**例子**　定位 Button 现有测试时可自动读取组件目录，关闭后同类请求需要确认。 [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [类别默认值与兼容字段](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/shared/AutoApprovalSettings.ts)

<a id="cline-edit-files-编辑类别"></a>

### Edit files · 编辑类别

**单次审批与类别预授权**　识别编辑工具 → 读取 editFiles → 执行或展示编辑审批

editor、replace、write、patch 和 delete 等受管编辑共用 editFiles。默认开启时按类别批准，关闭时走人工审批；旧的外部文件字段没有参与该类别回调的判定。

**例子**　为 Button 添加 aria-pressed 时，开关覆盖本次编辑；关闭后可先审阅 diff。 [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [类别默认值与兼容字段](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/shared/AutoApprovalSettings.ts) · [预览、批准与实际编辑](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-diff-edit-coordinator.ts)

<a id="cline-execute-commands-命令类别"></a>

### Execute commands · 命令类别

**单次审批与类别预授权**　识别命令工具 → 读取命令类别开关 → 批准或展示命令

run_commands 和 execute_command 进入同一回调，宿主读取历史命名的 executeSafeCommands 字段，UI 显示 Execute commands。默认关闭会询问，开启时按类别通过；该回调没有读取命令风险标记，也没有调用独立审查模型。

```text
├─ 开关开启 → 类别自动批准
└─ 开关关闭 → 展示命令确认卡片
```

**例子**　运行 Button 单测在出厂设置下需要确认；测试名本身不会使其自动通过。 [网页显示的类别名称](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/webview-ui/src/components/chat/auto-approve-menu/constants.ts) · [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [类别默认值与兼容字段](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/shared/AutoApprovalSettings.ts)

<a id="cline-fetch-web-content-网络工具类别"></a>

### Fetch web content · 网络工具类别

**单次审批与类别预授权**　识别抓取或搜索工具 → 读取 useBrowser → 发请求或问人

受管的 fetch_web_content、web_fetch 和 web_search 进入 useBrowser 类别，默认开启。关闭后每次匹配调用要确认；该开关控制工具授权，网络请求本身仍可能失败。

**例子**　补 Button 可访问性测试前查询公开规范，关闭该类别时会先看到网络工具审批。 [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [类别默认值与兼容字段](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/shared/AutoApprovalSettings.ts)

<a id="cline-use-mcp-servers-mcp-类别"></a>

### Use MCP servers · MCP 类别

**单次审批与类别预授权**　注册 MCP 工具 → 读取 useMcp → 批准后交给服务

会话为已发现的 MCP 工具注册审批策略，调用时宿主按服务名与工具名识别 MCP 类别。默认开启的 useMcp 对该组统一批准，关闭则询问；具体读写由被调用的 MCP 服务实现。

**例子**　用本地设计系统 MCP 核对 Button 变体，批准的是此次 MCP 调用；随后改源码另走编辑类别。 [类别与工具映射](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-tool-policies.ts) · [类别默认值与兼容字段](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/shared/AutoApprovalSettings.ts) · [本地 SDK 宿主](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/vscode-session-host.ts)

**本产品的适用边界**　仅覆盖真实 VS Code 宿主的本地会话。通用文档还描述 YOLO、按风险区分命令及工作区外二级开关；此版本地工厂传入 Plan/Act，类别回调按工具名判断。SDK 的独立 YOLO 预设、云任务以及其他客户端不能当作本扩展入口。 [用户切换模式与续跑](https://github.com/cline/cline/blob/v4.1.28/apps/vscode/src/sdk/sdk-mode-coordinator.ts) · [Plan 和 Act 的工具预设](https://github.com/cline/cline/blob/v4.1.28/sdk/packages/core/src/extensions/tools/presets.ts#L19-L58)


<a id="agent-goose"></a>

## Goose

v1.61.1 · 2026-11-26。CLI 和 Desktop 共享三种会话权限模式。规划配方、工具规则以及额外检查器各有独立入口。

**会话权限模式**　[Auto（默认）](#goose-auto-默认) · [Approve（手动审批）](#goose-approve-手动审批) · [Smart Approve（只读判断）](#goose-smart-approve-只读判断)

**持久工具规则**　[Always Allow](#goose-always-allow) · [Ask Before](#goose-ask-before) · [Never Allow](#goose-never-allow)

<a id="goose-auto-默认"></a>

### Auto（默认）

**会话权限模式**　收到工具请求 → 权限层允许 → 合并检查后执行

选择 auto 后，权限检查器对工具请求直接给出允许；调度器仍可合并其他检查器的询问或拒绝。Developer 的编辑和 shell 工具使用当前用户可访问的文件与命令。

**例子**　修改 Button.tsx 后运行组件测试，普通调用不因 Auto 本身弹窗。 [会话模式枚举及兼容测试](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/oi-kit-provider-types/src/goose_mode.rs) · [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [检查器结果合并](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/tool_inspection.rs) · [Developer 执行范围](https://github.com/aaif-goose/goose/blob/v1.61.1/documentation/docs/mcp/developer-mcp.md)

<a id="goose-approve-手动审批"></a>

### Approve（手动审批）

**会话权限模式**　查工具规则 → 未命中则询问 → 执行或拒绝该请求

选择 approve 后，宿主按工具名先查用户规则；命中允许、拒绝或询问就采用该结果，未配置的调用请求人工确认。常规路径按请求 ID 处理，手动模式不会自动把未知读取归为只读。

**例子**　未配规则时，读取测试目录和修改 Button 都可能分别弹出确认。 [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [按请求返回裁决及保存选择](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/agents/state_machine/tool_approval.rs)

<a id="goose-smart-approve-只读判断"></a>

### Smart Approve（只读判断）

**会话权限模式**　规则与注解 → 模型识别只读 ID → 放行或询问

先查用户规则，再看只读注解、扩展管理限制与已有询问记录。对剩余候选，额外的模型请求按工具参数返回严格只读的请求 ID；没被列出或无法分类就询问。肯定的只读判断仅覆盖该次调用，非只读结果可按工具名记为以后询问。

```text
├─ 已标注或判为只读 → 批准这次调用
└─ 无法确认只读 → 回到人工确认
```

**Prompt**　固定 system 模板将工具名、参数和请求 ID 标成待分析的数据。候选调用放在单独的消息里。模型用 read_only_request_ids 返回能确定为只读的 ID，宿主只按返回的 ID 放行对应调用。

**例子**　列出 Button 测试文件可直接通过；写入新断言通常要确认。 [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [只读分类请求与解析](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_judge.rs) · [Goose 分类器的 system 模板](https://github.com/aaif-goose/goose/blob/66a0e6ce7c1cbe7da735779adcbf2035144f2906/crates/goose/src/prompts/permission_judge.md)

<a id="goose-always-allow"></a>

### Always Allow

**持久工具规则**　选择工具 → 保存允许 → 后续匹配放行

在工具权限设置或确认窗口中为工具选择始终允许，宿主按工具名写入用户配置。后续适用模式下该工具跳过权限层确认，授权范围可跨路径和会话。

**例子**　允许 edit 后，编辑 Button 和另一个组件都可能直接通过。 [持久化工具规则](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/config/permission.rs) · [按请求返回裁决及保存选择](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/agents/state_machine/tool_approval.rs) · [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs)

<a id="goose-ask-before"></a>

### Ask Before

**持久工具规则**　匹配工具名 → 显示请求 → 按本次答复处理

为指定工具配置 Ask Before 后，权限检查器优先要求确认，每个新请求分别决定。允许本次只放行当前请求，拒绝则结束该调用。

**例子**　把 shell 设为询问，先看本次运行的是哪个组件测试。 [持久化工具规则](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/config/permission.rs) · [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [按请求返回裁决及保存选择](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/agents/state_machine/tool_approval.rs)

<a id="goose-never-allow"></a>

### Never Allow

**持久工具规则**　保存禁止 → 匹配工具名 → 拒绝执行

在设置中选择禁止，或在支持的确认入口选择始终拒绝，宿主保存工具名。后续适用模式中匹配的请求直接拒绝，其他工具沿用各自规则。

**例子**　禁止 write 后，模型用它创建 Button.test.tsx 会收到拒绝。 [持久化工具规则](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/config/permission.rs) · [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [按请求返回裁决及保存选择](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/agents/state_machine/tool_approval.rs)

**本产品的适用边界**　Goose 还可以按提示或配方先规划。v1.61.1 的权限枚举只有上述三种，旧 chat 配置读取为 approve。Developer 本地扩展在宿主运行，容器部署可再限定它实际能访问的文件和网络。 [会话模式枚举及兼容测试](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/oi-kit-provider-types/src/goose_mode.rs) · [权限检查顺序](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/permission/permission_inspector.rs) · [检查器结果合并](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/goose/src/tool_inspection.rs) · [Developer 执行范围](https://github.com/aaif-goose/goose/blob/v1.61.1/documentation/docs/mcp/developer-mcp.md) · [官方规划方式及旧命令退役说明](https://github.com/aaif-goose/goose/blob/v1.61.1/documentation/blog/2025-12-19-does-your-ai-agent-need-a-plan/index.md) · [会话模式枚举及兼容测试](https://github.com/aaif-goose/goose/blob/v1.61.1/crates/oi-kit-provider-types/src/goose_mode.rs) · [Developer 执行范围](https://github.com/aaif-goose/goose/blob/v1.61.1/documentation/docs/mcp/developer-mcp.md)


<a id="agent-openhands"></a>

## OpenHands Python SDK

v1.66.0 · 2026-12-02。Python 应用组装 Agent、Conversation 和 Workspace。每个工具动作可以得到风险分数，决定是否停下等人的单位通常是整批待执行动作。

**会话确认策略**　[NeverConfirm（SDK 默认）](#openhands-neverconfirm-sdk-默认) · [AlwaysConfirm](#openhands-alwaysconfirm) · [ConfirmRisky](#openhands-confirmrisky)

**规划与开发工具预设**　[Planning Agent](#openhands-planning-agent) · [默认开发代理](#openhands-默认开发代理)

**可组合的风险分析器**　[LLMSecurityAnalyzer（行动模型自评）](#openhands-llmsecurityanalyzer-行动模型自评) · [ToolShieldLLMSecurityAnalyzer（独立模型）](#openhands-toolshieldllmsecurityanalyzer-独立模型) · [GraySwanAnalyzer](#openhands-grayswananalyzer) · [PatternSecurityAnalyzer](#openhands-patternsecurityanalyzer) · [PolicyRailSecurityAnalyzer](#openhands-policyrailsecurityanalyzer) · [EnsembleSecurityAnalyzer](#openhands-ensemblesecurityanalyzer)

<a id="openhands-neverconfirm-sdk-默认"></a>

### NeverConfirm（SDK 默认）

**会话确认策略**　产生动作 → 策略无需确认 → 分派工具

新建会话默认采用 NeverConfirm，策略对任何风险评级都返回无需确认。工具只在其工作区和已注册能力范围内执行，独立钩子仍可阻止调用。

**例子**　普通本地会话可以直接运行 Button 单测；容器会话在容器内运行。 [会话默认值](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/conversation/state.py#L182-L189) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py) · [前置钩子的调度](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/hooks/manager.py)

<a id="openhands-alwaysconfirm"></a>

### AlwaysConfirm

**会话确认策略**　聚合本轮动作 → 暂停等待确认 → 继续或拒绝整批

宿主设置 AlwaysConfirm 后，常规工具动作一律请求确认；单独的思考、结束等内部动作有豁免。某动作需确认时整批待执行动作暂停，应用展示并接受或拒绝这一批，本次答复不会形成永久工具规则。

**例子**　同轮修改 Button 并运行单测时，可先展示两个动作再让用户决定。 [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py) · [整批确认分支](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/agent/agent.py#L1301-L1385) · [人工确认示例](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/examples/01_standalone_sdk/04_confirmation_mode_example.py)

<a id="openhands-confirmrisky"></a>

### ConfirmRisky

**会话确认策略**　逐动作评分 → 比较阈值 → 整批执行或等待

宿主设置阈值后，策略逐个比较分析器给出的风险，默认 HIGH 及以上要问，UNKNOWN 默认也要问。所有动作均低于阈值才直接执行；任一命中就暂停整批，未装分析器时常规动作按 UNKNOWN 处理。

```text
├─ 所有动作低于阈值 → 执行待处理批次
└─ 任一 HIGH 或 UNKNOWN → 默认暂停整批
```

**例子**　组件编辑评为 LOW、测试动作评为 UNKNOWN 时，两项一起等待。 [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py) · [整批确认分支](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/agent/agent.py#L1301-L1385)

<a id="openhands-planning-agent"></a>

### Planning Agent

**规划与开发工具预设**　搜索与查看 → 只写计划文件 → 交给实施代理

调用 get_planning_agent 提供搜索和受限编辑器。编辑器允许查看源码，修改操作只接受指定计划文件，新项目默认使用 .agents_tmp/PLAN.md；实施示例另建普通代理会话读取计划。

**例子**　为 Button 新增 loading 态时先写计划；规划编辑器会拒绝直接修改 Button.tsx。 [preset/planning.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-tools/openhands/tools/preset/planning.py) · [planning_file_editor/definition.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-tools/openhands/tools/planning_file_editor/definition.py) · [规划与实施双会话示例](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/examples/01_standalone_sdk/24_planning_agent_workflow.py)

<a id="openhands-默认开发代理"></a>

### 默认开发代理

**规划与开发工具预设**　注册工具 → 产生动作并检查 → 执行并回传结果

get_default_agent 装配终端、文件编辑器和任务跟踪等工具，具体清单受 cli_mode 等参数影响。模型提出工具动作，会话的确认策略先决定是否暂停，获准后在所选 workspace 执行。

**例子**　修改 Button 的文本后，调用终端运行其渲染测试。 [preset/default.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-tools/openhands/tools/preset/default.py) · [整批确认分支](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/agent/agent.py#L1301-L1385)

<a id="openhands-llmsecurityanalyzer-行动模型自评"></a>

### LLMSecurityAnalyzer（行动模型自评）

**可组合的风险分析器**　提示行动模型评分 → 读取动作标签 → 交给确认策略

启用后，分析器读取行动模型随工具动作提交的 security_risk。宿主可在该模型的系统提示中替换评分指引，缺失自评得到 UNKNOWN；是否询问仍由确认策略决定。

**例子**　模型为补充 Button 的断言标注 LOW，ConfirmRisky 依阈值处理。 [security/llm_analyzer.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/llm_analyzer.py) · [系统提示配置示例](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/examples/01_standalone_sdk/32_configurable_security_policy.py) · [整批确认分支](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/agent/agent.py#L1301-L1385)

<a id="openhands-toolshieldllmsecurityanalyzer-独立模型"></a>

### ToolShieldLLMSecurityAnalyzer（独立模型）

**可组合的风险分析器**　采集动作与历史 → 独立模型评分 → 按风险执行或询问

安装该分析器时，宿主为每个待评动作另发模型请求，提供动作和近期历史，也可加入工具专用指引。请求失败或无法解析得到 UNKNOWN，ConfirmRisky 默认转人工。

**例子**　模型拟批量更新按钮快照；评分服务不可用时，默认等用户确认。 [security/toolshield_llm_analyzer.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/toolshield_llm_analyzer.py) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py)

<a id="openhands-grayswananalyzer"></a>

### GraySwanAnalyzer

**可组合的风险分析器**　构造评估请求 → 映射服务结果 → 交给确认策略

配置后通过 GraySwan 服务评估动作，并将服务的分数或判定映射到 SDK 风险等级。服务出错或响应缺失时可以返回 UNKNOWN，宿主策略决定该批是否等待。

**例子**　评估 Button 集成测试动作时，服务无结果会触发默认的未知风险询问。 [grayswan/analyzer.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/grayswan/analyzer.py) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py)

<a id="openhands-patternsecurityanalyzer"></a>

### PatternSecurityAnalyzer

**可组合的风险分析器**　提取执行片段 → 匹配风险模式 → 按阈值裁决

宿主在可执行动作片段上应用本地模式与命令解析，返回风险等级；无法充分处理的相关结构可能返回 UNKNOWN。评分给 ConfirmRisky 使用，匹配模式本身不等于拒绝。

**例子**　对本地 Button 单测命令分类；若无风险信号可随低风险批次执行。 [defense_in_depth/pattern.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/defense_in_depth/pattern.py) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py)

<a id="openhands-policyrailsecurityanalyzer"></a>

### PolicyRailSecurityAnalyzer

**可组合的风险分析器**　解析命令 → 检查预设规则 → 提交风险等级

宿主检查可执行片段是否触及预定义的高风险操作。命中返回 HIGH，相关结构无法解析返回 UNKNOWN，未命中返回 LOW；最终是否询问由策略决定。

**例子**　只运行组件快照测试且没有命中规则时，该分析器返回 LOW。 [defense_in_depth/policy_rails.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/defense_in_depth/policy_rails.py) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py)

<a id="openhands-ensemblesecurityanalyzer"></a>

### EnsembleSecurityAnalyzer

**可组合的风险分析器**　运行子分析器 → 合并风险 → 应用确认策略

宿主把同一动作交给多个分析器，默认取已知等级中的最高值，全部未知才返回 UNKNOWN；子分析器异常按 HIGH 计入。配置 propagate_unknown 后，任何 UNKNOWN 都使组合结果为 UNKNOWN。

**例子**　组件测试动作得到 LOW 和 HIGH 时，默认 ConfirmRisky 会暂停。 [security/ensemble.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/ensemble.py) · [security/confirmation_policy.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/security/confirmation_policy.py)

**本产品的适用边界**　宿主应用接收暂停事件，再恢复或拒绝待执行批次。相同的确认策略可配 LocalWorkspace 或 DockerWorkspace：确认通过的动作分别在宿主或容器执行。 [workspace/local.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-sdk/openhands/sdk/workspace/local.py) · [docker/workspace.py](https://github.com/OpenHands/software-agent-sdk/blob/v1.66.0/openhands-workspace/openhands/workspace/docker/workspace.py)


<a id="agent-cursor"></a>

## Grok Build（原 Cursor 桌面）

桌面 Agents Window · 2026-12-03 核对。本文入口是 Agents Window 及其编辑器和内置浏览器。桌面工作流决定代理要做什么，Run Mode 决定 shell、MCP、Fetch 等调用是否要人批准。

**桌面 Agent 工作流**　[Agent](#cursor-agent) · [Ask](#cursor-ask) · [Plan](#cursor-plan) · [Debug](#cursor-debug) · [Custom Mode（技能）](#cursor-custom-mode-技能) · [Design Mode（内置浏览器）](#cursor-design-mode-内置浏览器)

**工具运行模式**　[Auto-review](#cursor-auto-review) · [Allowlist](#cursor-allowlist) · [Run Everything](#cursor-run-everything)

<a id="cursor-agent"></a>

### Agent

**桌面 Agent 工作流**　检索组件 → 应用编辑 → 按规则运行检查

在模式选择器选 Agent 后，模型检索相关文件、修改工作区并可调用终端迭代。普通源文件编辑立即写盘，之后可在 diff 拒绝；受保护配置、终端及外部工具另走对应的审批。

**例子**　修 Button 禁用态并补测试，先看到文件变化，再由 Run Mode 决定测试命令能否启动。 [桌面工作流选择器](https://docs.grok.com/build/agents-window/help/ai-features/agent) · [桌面工具与工作区信任](https://docs.grok.com/build/agents-window/agent/security) · [品牌与桌面入口](https://grok.com/news/cursor-is-now-grok-build)

<a id="cursor-ask"></a>

### Ask

**桌面 Agent 工作流**　选择 Ask → 读取与搜索 → 回答并停在对话

选择 Ask 后，代理读取或搜索代码并在对话里回答，桌面把该工作流定义为只读。要把建议写入项目，由用户转到有编辑能力的工作流。

**例子**　询问 Button 为何吞掉点击事件，可得到代码解释和修改建议。 [Ask 只读入口](https://docs.grok.com/build/agents-window/help/ai-features/ask-mode) · [桌面工作流选择器](https://docs.grok.com/build/agents-window/help/ai-features/agent)

<a id="cursor-plan"></a>

### Plan

**桌面 Agent 工作流**　调查与澄清 → 审阅计划 → Build 或修改方案

在选择器或快捷键进入 Plan，代理先调查仓库、询问需求并产出可编辑的计划。用户审阅并选择 Build 后才进入实现，也可先修订计划；文档说明了交互顺序，未承诺整台机器只读。

**例子**　让代理先列出 Button 键盘交互和回归测试，再决定是否构建。 [桌面 Plan](https://docs.grok.com/build/agents-window/agent/plan-mode)

<a id="cursor-debug"></a>

### Debug

**桌面 Agent 工作流**　提出假设并加日志 → 用户复现 → 修复、验证与清理

选择 Debug 后，代理先提出假设，在相关代码加入采样日志并请用户复现。它用本地调试服务收集的运行证据定位问题，做定点修改，验证后清理探针。

**例子**　复现按钮双击触发两次，依据事件日志调整处理函数并重跑测试。 [Debug 调试流程](https://docs.grok.com/build/agents-window/agent/debug-mode)

<a id="cursor-custom-mode-技能"></a>

### Custom Mode（技能）

**桌面 Agent 工作流**　选择技能 → 持续提供技能说明 → 工具照常审批

将技能选为 Custom Mode 后，该技能的说明在会话中持续指导模型。技能可规定先读测试或按某种风格写代码，工具调用仍使用桌面的 Run Mode。

**例子**　把无障碍检查技能固定在当前会话，让代理为 Button 补键盘测试。 [自定义模式与提示上下文](https://docs.grok.com/build/agents-window/agent/prompting)

<a id="cursor-design-mode-内置浏览器"></a>

### Design Mode（内置浏览器）

**桌面 Agent 工作流**　选中页面元素 → 发送标注及上下文 → 代理修改源码

在 Agents Window 的浏览器打开 Design Mode，对页面元素留下标注。宿主把标注及页面上下文发给代理，代理据此修改代码，后续标注作为跟进消息处理。

**例子**　在本地预览圈出过窄的 Button，标明目标间距后检查组件 diff。 [浏览器 Design Mode](https://docs.grok.com/build/agents-window/agent/design-mode)

<a id="cursor-auto-review"></a>

### Auto-review

**工具运行模式**　匹配清单 → 尝试沙箱 → 分类器裁决或询问

桌面 3.6 起提供此默认模式。允许清单命中即执行，否则可入沙箱的 shell 先在箱内执行，剩余 shell、MCP、Fetch 请求或受限失败后的重试交给后端分类器；分类器可只读查看本地脚本。获准后执行，受阻则由代理换方案或请求人工批准。

```text
├─ 命中允许清单 → 直接执行
├─ shell 可受限执行 → 在沙箱尝试
└─ 其余候选 / 越界重试 → 后端分类器评审
```

**例子**　运行 Button 测试时，分类器可先读测试脚本，再判断是否允许其所需的额外访问。 [运行模式、沙箱与历次变更](https://docs.grok.com/build/agents-window/agent/security/run-modes) · [允许清单与评审指引](https://docs.grok.com/build/agents-window/reference/permissions)

<a id="cursor-allowlist"></a>

### Allowlist

**工具运行模式**　匹配允许清单 → 尝试可用沙箱 → 剩余请求询问

选择 Allowlist 后，宿主按已配置的命令或 MCP 工具清单识别许可，无模型分类。若开启 sandbox，适合的未列名 shell 仍可在箱内执行；其余未获准调用需用户决定。

**例子**　允许反复运行 Button 单测，未列入范围的外部测试工具仍可能弹窗。 [运行模式、沙箱与历次变更](https://docs.grok.com/build/agents-window/agent/security/run-modes) · [允许清单与评审指引](https://docs.grok.com/build/agents-window/reference/permissions)

<a id="cursor-run-everything"></a>

### Run Everything

**工具运行模式**　检查可用模式 → 自动通过普通调用 → 适用额外保护

在桌面选择 Run Everything 后，Run Mode 自动通过调用，不引入 shell 沙箱或分类器。独立启用的删除、外部文件或浏览器保护仍可能要求确认，管理员可限制模式可见性。

**例子**　代理直接启动 Button 测试；若要删除旧快照，单独启用的删除保护可介入。 [运行模式、沙箱与历次变更](https://docs.grok.com/build/agents-window/agent/security/run-modes)

**本产品的适用边界**　截至 2026-12-03。配套 Grok Build TUI 有独立的 Ask、Auto、Always-approve 选择器，本产品条目只描述桌面行为。公开资料说明分类器的输入、工具及结果，未公开完整内部提示。 [运行模式、沙箱与历次变更](https://docs.grok.com/build/agents-window/agent/security/run-modes) · [允许清单与评审指引](https://docs.grok.com/build/agents-window/reference/permissions)


<a id="agent-copilot"></a>

## GitHub Copilot CLI

v1.0.119（2026-12-02 UTC）；GitHub Docs 固定提交 25e36668。终端的 Interactive、Plan、Autopilot 决定如何推进任务。Manual、Assisted、Allow All 决定如何处理权限请求，执行位置和本地沙箱另行配置。

**会话工作流**　[Interactive](#copilot-interactive) · [Plan](#copilot-plan) · [Autopilot](#copilot-autopilot) · [Plan-then-autopilot](#copilot-plan-then-autopilot)

**权限模式**　[Manual](#copilot-manual) · [Assisted permissions](#copilot-assisted-permissions) · [Allow All](#copilot-allow-all)

**本地执行边界**　[本地沙箱（MXC）](#copilot-本地沙箱-mxc)

<a id="copilot-interactive"></a>

### Interactive

**会话工作流**　接收任务 → 按权限执行工具 → 需要时停下询问

正常启动或选择 interactive 后，CLI 根据用户消息调用工具，需要方向或审批时可停下来与人交互。工具是否自动通过由另选的权限模式决定。

**例子**　用户要求修正 Button，代理可以在继续测试前询问预期交互。 [会话入口与命令](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/reference/copilot-cli-reference/cli-command-reference.md) · [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md) · [发布 v1.0.119](https://github.com/github/copilot-cli/releases/tag/v1.0.119)

<a id="copilot-plan"></a>

### Plan

**会话工作流**　调查项目 → 生成私有计划 → 审阅后执行

输入 /plan 或选择 Plan 后，CLI 拦截可识别的项目编辑、补丁和写入型 shell，允许在私有规划区写计划，研究子任务继承限制。用户可以修订或批准计划再进入执行；官方注明这是对可识别修改的宿主检查，不能视为全盘只读。

**例子**　先列出 Button 禁用态需要改的组件和测试，审阅阶段不应用普通源码补丁。 [会话入口与命令](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/reference/copilot-cli-reference/cli-command-reference.md) · [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md)

<a id="copilot-autopilot"></a>

### Autopilot

**会话工作流**　接收目标 → 循环执行与验证 → 完成或受限停止

切到 Autopilot 或启动时指定该模式，代理可跨多个模型回合自行推进，直到完成、停止或达到适用限制。用户另选权限策略，仍需人工批准的动作在该模式下被拒绝；有评审解释时返回给代理调整。

**例子**　让代理持续修复 Button 的单测；后续操作需人工同意时不会无限等待弹窗。 [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md) · [会话入口与命令](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/reference/copilot-cli-reference/cli-command-reference.md)

<a id="copilot-plan-then-autopilot"></a>

### Plan-then-autopilot

**会话工作流**　启动组合模式 → 生成计划 → 自动进入 Autopilot

显式组合 --plan --mode autopilot 后，CLI 先按 Plan 调查并生成计划，计划就绪即自动转 Autopilot。该组合预先授权工作流转换，后续工具仍走会话的权限与沙箱策略。

**例子**　自动化任务先制定 Button 迁移方案，再自行改代码和跑测试，中间不等待人工审计划。 [会话入口与命令](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/reference/copilot-cli-reference/cli-command-reference.md)

<a id="copilot-manual"></a>

### Manual

**权限模式**　查询规则与授权 → 显示未决请求 → 拒绝或按范围记忆

在 /permissions 选择 manual，宿主先检查已有规则和批准记录。尚未解决的请求才向用户展示；可以拒绝、单次允许，或按请求类型记到会话结束、当前仓库或目录的未来会话。

**例子**　允许本次运行 Button 单测，不给其他测试命令作永久授权。 [Assisted 判定与失败回退](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/concepts/customizations/allowing-safe-commands.md) · [目录信任与范围授权](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/set-up-copilot-cli/configure-copilot-cli.md)

<a id="copilot-assisted-permissions"></a>

### Assisted permissions

**权限模式**　先查确定规则 → 评审剩余适格请求 → 执行、询问或拒绝

选择 Assisted 后，宿主先处理已有规则和人工批准，再让评审模型判断尚未解决且适格的命令、路径或 URL 请求是否安全并符合任务。模型有把握才自动批准；无法评估或评审不可用时，交互会话问人，Autopilot 和非交互会话拒绝未决项。企业 deny 持续生效，沙箱外执行申请不由模型批准。

```text
├─ 评审有把握 → 批准这次请求
├─ 仍需人，交互会话 → 展示人工确认
└─ 仍需人，Autopilot → 拒绝这个请求
```

**例子**　评审结合“修 Button 并跑单测”的授权判断测试命令，无法确认的附带操作交还宿主。 [Assisted 判定与失败回退](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/concepts/customizations/allowing-safe-commands.md) · [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md)

<a id="copilot-allow-all"></a>

### Allow All

**权限模式**　选择广泛授权 → 检查强制限制 → 按有效环境执行

在当前会话选择 Allow All 后，CLI 广泛批准工具、路径和 URL；显式 deny 与企业限制仍可拦截。选项的授权范围与会话是否自动继续分别计算，是否关掉沙箱要看界面明确说明和组织策略。

**例子**　允许编辑 Button 并立即运行测试；若企业强制沙箱，测试进程仍受限制。 [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md) · [会话入口与命令](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/reference/copilot-cli-reference/cli-command-reference.md)

<a id="copilot-本地沙箱-mxc"></a>

### 本地沙箱（MXC）

**本地执行边界**　解析有效策略 → 选择系统后端 → 约束工具或报告失败

开启 /sandbox 后，CLI 通过 Microsoft eXecution Container 为支持的工具操作或子进程落实文件和网络策略，CLI 主进程自身在外。macOS 使用 Seatbelt，Linux 使用 bubblewrap，Windows 使用受支持的隔离后端；普通偏好遇到不支持的主机可提示后本次关闭，企业要求不可用即失败时则停止执行。

**例子**　Button 测试获准运行后，能读取哪些 fixture、能否联系测试服务继续由沙箱决定。 [本地沙箱底座](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/concepts/security-governance-and-network-settings/about-cloud-and-local-sandboxes.md) · [本地沙箱配置](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/cloud-and-local-sandboxes/configuring-local-sandbox-settings.md)

**本产品的适用边界**　截至 2026-12-03。仅指独立 copilot CLI。权限默认值可受组织、用户设置和会话恢复影响；未配置的新会话可能是 Manual 或 Assisted。 [Assisted 判定与失败回退](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/concepts/customizations/allowing-safe-commands.md) · [Autopilot 与授权的独立性](https://github.com/github/docs/blob/25e3666845c5e8b5958c3cce76acc0d72e48bd6c/content/copilot/how-tos/copilot-cli/use-copilot-cli/use-autopilot-mode.md)


<a id="agent-kiro"></a>

## Kiro 本地 CLI V3

CLI 3.8.1 · 2026-12-01；权限文档更新于 2026-11-30。本地 V3 的工作流决定怎样规划，权限规则决定一次工具调用能否开始，命令沙箱再限制获准进程。规则按 deny、ask、allow、evaluate 的顺序合并。

**会话工作流**　[Default / Vibe 对话](#kiro-default-vibe-对话) · [Plan](#kiro-plan)

**交互审批选择**　[Ask for approval（默认未决动作）](#kiro-ask-for-approval-默认未决动作)

**可组合的权限预设**　[read-workspace](#kiro-read-workspace) · [read-all](#kiro-read-all) · [edit-workspace](#kiro-edit-workspace) · [read-only-shell](#kiro-read-only-shell) · [dev-shell](#kiro-dev-shell) · [allow-all](#kiro-allow-all) · [approve-for-me](#kiro-approve-for-me)

<a id="kiro-default-vibe-对话"></a>

### Default / Vibe 对话

**会话工作流**　描述修改 → 模型选择工具 → 检查后实施

从默认代理开始对话，模型可直接调查、编辑或测试；这个工作流没有固定的需求、设计、任务文档。每次真正使用工具仍由当前会话的权限规则判断。

**例子**　直接让 Kiro 修 Button 禁用态并补一个断言。 [内置代理与入口](https://kiro.dev/docs/custom-agents/built-in/) · [Quick Spec 与 Vibe 的区别](https://kiro.dev/docs/specs/quick-spec/) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-plan"></a>

### Plan

**会话工作流**　只读探索 → 用户审阅计划 → 批准后交接

在入口选择 Plan 或通过 /plan 切换后，代理通过提问、文件读取、代码搜索等形成计划；此阶段没有文件写入、命令执行及 MCP 工具。用户可以继续修改计划，明确批准后，本地 V3 将计划交给实施代理，后续工具仍受权限管控。

**例子**　先规划 Button 键盘交互与测试，在批准前不修改组件。 [Plan 探索能力与交接](https://kiro.dev/docs/specs/plan/) · [CLI 规划命令](https://kiro.dev/docs/reference/slash-commands/#plan)

<a id="kiro-ask-for-approval-默认未决动作"></a>

### Ask for approval（默认未决动作）

**交互审批选择**　匹配已有规则 → 未决动作询问 → 按答复处理

在 /permissions 的 Policies 中选择后，移除工作区的自动评审预设。宿主先应用规则和内置默认值，工作区读取及常见只读命令通常可直接执行；未决调用询问，明确禁止的直接拒绝。

**例子**　先读取 Button.tsx；没有写入许可时，修改组件会弹出确认。 [CLI 命令入口](https://kiro.dev/docs/reference/slash-commands/) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-read-workspace"></a>

### read-workspace

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 read-workspace，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。该预设的 fs_read 只覆盖工作区，更高优先级的拒绝和询问仍生效。

**例子**　读取 Button.test.tsx 可直接通过，修改它仍按其他规则询问。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-read-all"></a>

### read-all

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 read-all，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。预设允许任意路径的文件读取，并包括 web_fetch 与 web_search，更高优先级的拒绝和询问仍生效。

**例子**　可以读取共享测试夹具并查询文档；写组件仍需另有许可。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-edit-workspace"></a>

### edit-workspace

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 edit-workspace，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。预设允许工作区内的 fs_read 与 fs_write，更高优先级的拒绝和询问仍生效。

**例子**　普通 Button.tsx 可直接修改，执行测试命令单独判断。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-read-only-shell"></a>

### read-only-shell

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 read-only-shell，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。预设允许列出的系统信息和 Git、npm 等工具的只读查询，更高优先级的拒绝和询问仍生效。

**例子**　查看组件改动的 git diff 可以放行；运行实际单测另行判断。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-dev-shell"></a>

### dev-shell

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 dev-shell，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。预设允许只读命令集，以及指定的 Git 写操作、构建工具和工作区文件命令，更高优先级的拒绝和询问仍生效。

**例子**　用受支持的 npm 命令运行 Button 测试可放行，新的工具命令仍按其他规则判断。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-allow-all"></a>

### allow-all

**可组合的权限预设**　选择预设 → 展开能力规则 → 合并后判定

客户端在创建或加载会话时请求 allow-all，也可将它列入用户或工作区权限文件；宿主展开相应的允许规则。该预设对 sandbox_network 之外的全部能力添加 allow，更高优先级的拒绝和询问仍生效。

**例子**　Button 编辑和测试都可匹配允许；受保护路径及沙箱网络规则仍有效。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [权限规则、优先级与范围](https://kiro.dev/docs/permissions/)

<a id="kiro-approve-for-me"></a>

### approve-for-me

**可组合的权限预设**　载入工作区预设 → 先走规则再分类 → 放行、阻止或询问

交互式本地 V3 在 /permissions 启用后，把预设写入工作区权限文件。分类器可用时先允许普通工作区读写和列出的只读命令，再对规则未决的动作评估，得到允许、阻止或询问；分类器不可用时整个预设不贡献规则，恢复常规判定。

```text
├─ 已匹配允许规则 → 直接执行
├─ 未决且可评估 → 分类器允许、阻止或询问
└─ 分类器不可用 → 恢复常规规则
```

**例子**　普通 Button 编辑通常直接放行；未被规则决定的测试命令才可能交给分类器。 [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [本地 V3 自动审批首发说明](https://kiro.dev/changelog/cli/2-36/)

**本产品的适用边界**　Approve for me 的交互选项会将同名预设写入工作区。ACP 客户端请求的允许类预设通常仅在当前会话内存中有效。可选的本地命令沙箱约束 shell 及其子进程，文件工具由独立的权限规则控制。公开资料给出分类器结果，完整线上 prompt 未披露。 [本地沙箱及平台差异](https://kiro.dev/docs/sandbox/) · [官方预设完整清单](https://kiro.dev/docs/permissions/#available-presets) · [本地 V3 自动审批首发说明](https://kiro.dev/changelog/cli/2-36/)

## 如何使用这些结论

如果要为 pylon 选择参照实现，先决定要改哪一道关。要让普通组件修改继续在沙箱内运行，只替用户处理越界审批，可以读 Codex 的 Approve for me。要保留“一个程序审一次”的交互，可以读 Claude Code 的 Code Mode，并看内部工具如何保留自己的权限检查。若目标是让 Plan 确实不能写源码，可以并读 pylon 的只读进程沙箱和 OpenHands 的受限计划编辑器。

pylon 取自本地提交 757ec94。此前在同一提交重建了 daemon，Zig 35 项、Python 17 项、Bun 42 项测试通过。Auto 的 E2E 使用模拟 Responses 服务，验证审批与执行衔接。其余产品核对固定版本源码或官方文档，示例按实现推演；线上模型的准确率未经同题测量。 [本地权限 E2E](../tests/e2e_daemon.test.ts#L227) · [沙箱与 Auto 测试](../tests/e2e_daemon.test.ts#L872)

