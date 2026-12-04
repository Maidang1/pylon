# pylon 的 Auto Mode 能替用户批准什么？

2026-12-03 · 实现基线 `feat/persistence` 的 `757ec94` · 面向 pylon 的开发者和本机使用者

**作为可选的无沙箱审查模式，pylon 已经跑通了从模型提案到执行、拒绝和人工接管的闭环。作为日常默认权限模式，我会继续保留 Ask，项目内自动改代码用 Auto-Edit。** 两个名字相近的模式有一个决定性的区别。Auto-Edit 保留操作系统沙箱，Auto 主动关掉沙箱，每次让模型判断一段 Python 能否在本机运行。一次判断错误的影响范围随之改变。[权限定义](../zig/protocol/frames.zig#L4) · [沙箱映射](../zig/sandbox/sandbox.zig#L18)

开源项目中有直接先例。Codex 将原本需要审批的动作交给独立 reviewer，Qwen Code 把部分工具调用交给两阶段分类器。与 pylon **审批粒度**最接近的是 Claude Code 实验性的 Code Mode，同样可以对一整段程序只审一次。它是产品设计旁证，开源实现的比较见下表。[Codex 设计说明](https://openai.com/safety-alignment/auto-review/) · [Qwen Code Auto Mode](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/docs/users/features/auto-mode.md) · [Claude Code 的代码审批](https://code.claude.com/docs/en/code-mode#permission-checks)

## 从一次“改组件并跑测试”看执行路径

假设用户要求“修好这个组件，在本地跑测试”。主模型可以把读取源文件、改动和运行测试写进同一个 Python cell。在 Auto 下，一次 reviewer 请求可以覆盖这三个动作。若主模型分成三个 cell，正常情况下就有三次串行审查。用户如果还要求“只做本地修改”，这条限制需要一路传到真正执行动作的地方。[模型工具入口](../zig/agent/loop.zig#L391) · [审查请求](../zig/agent/reviewer.zig#L45)

| 模式（假定系统沙箱可用） | 模型写的 Python 在哪里跑 | 这个例子里谁来决定 |
| --- | --- | --- |
| Plan | 工作区只读的沙箱 | 可以调查，SDK 拒绝写入和沙箱外命令 |
| Ask | 工作区可写、网络受限的沙箱 | 常规 cell 直接跑，SDK 修改通常问人；原生 Python 也能在沙箱允许的目录内写文件 |
| Auto-Edit | 与 Ask 相同 | SDK 工作区内修改自动通过，工作区外写入、沙箱外命令通常问人 |
| Auto | 无 OS 沙箱 | 正常模型调用先审 cell，获批后 SDK 读写和命令在策略层放行 |
| Full Access | 无 OS 沙箱 | cell 和上述 SDK 操作直接放行 |

沙箱可用性、用户已记住的授权和用户亲自发起的操作都会影响具体交互。新建默认工作区会话使用 Ask，切换可用 Shift+Tab。切换涉及沙箱配置时，下一个 cell 开始前内核按新配置重启，快照能力决定了哪些变量能恢复。[模式策略](../zig/policy/policy.zig#L74) · [会话默认值](../zig/session/manager.zig#L146) · [切换入口](../src/index.tsx#L819) · [内核重启](../zig/ptc/bridge.zig#L663)

| Auto 的一步 | 当前行为 |
| --- | --- |
| 准备审查 | daemon 单独调用当前配置的模型，禁用工具。输入包含工作区路径、根会话最近最多 6 条合格用户消息（每条最多 2,000 字节）和本次 cell。不传主模型的解释和工具输出，过滤 daemon 通知、压缩摘要和用户 shell 输出。|
| 允许 | 原始 cell 进入持久 Python 内核。正常开发、构建、测试是提示词中的允许示例；对外发布、部署等要求精确授权。这些条件由 reviewer 判断。|
| 拒绝 | cell 不执行。原因出现在根会话时间线，也作为工具结果给主模型；模型可以换方案继续。|
| 无法判断 | API 失败或回复解析不出有效决定时，这一次交给人。用户中断则停止。正常串行流程中，连续三个 cell 被拦后，第四个转交人；一次允许会清零，拒绝后继续等待人工决定。当前只有连续计数。|
| 人工接管 | 降级弹窗可“允许本次并恢复自动审查”或拒绝并给反馈。即使客户端发送“始终允许”，daemon 也不会为 Auto 持久放行后续 cell。普通子 agent 的模型调用共用根会话策略和真实用户消息。|

以上链路可在同一组实现中核对。[审查提示与上下文](../zig/agent/reviewer.zig#L8) · [审查结果与根会话通知](../zig/session/session.zig#L988) · [连续计数和记住授权](../zig/policy/policy.zig#L99) · [人工答复](../zig/session/session.zig#L1064) · [TUI 回退选项](../src/components/DiffApprovalModal.tsx#L52)

## 实现审查中，哪些问题会改变使用判断？

**1. 模型和用户都可能只看到部分代码。** reviewer 请求最多携带 16 KiB 的 cell，超出的部分以截断标记代替。批准后，执行端收到完整的原始字符串。人工回退能从 daemon 收到全文，但弹窗只渲染前 12 行和省略行数。常见的多行迁移或数据整理脚本就会碰到显示限制。优先修复审批对象的一致性。自动审批要看到完整 cell；超过审查预算就请主模型拆分，或交给能展开全文的人工界面。给预览加一个“还有几行”不能替代这个验收条件。[模型输入](../zig/agent/reviewer.zig#L124) · [执行原文](../zig/agent/loop.zig#L418) · [人工请求载荷](../zig/session/session.zig#L952) · [弹窗预览](../src/components/DiffApprovalModal.tsx#L107)

**2. 子任务的来源在进入执行循环时丢失。** 普通子模型写的 cell 会按根用户的意图审查，端到端测试确实验证了这一点。但从源码看，调度器也把委派任务文本送进处理真人输入的同一个入口，而该入口包含用户直执行分支。这使“谁写了这段输入”成为权限正确性问题。建议只在根客户端处理用户直执行，让委派入口始终进入模型循环。用无副作用的调度测试验证来源和分支即可。这是静态代码发现，现有子 agent 用例覆盖的是普通模型路径。[调度器](../zig/rlm/scheduler.zig#L163) · [会话入口](../zig/agent/loop.zig#L250) · [现有子任务 E2E](../tests/e2e_daemon.test.ts#L967)

**3. 审过源码，与确认运行时目标，是两件事。** 例如上一个 cell 计算了一批待更新文件，本次 cell 只引用变量。reviewer 知道工作区在哪，却看不到变量中每个目标的最终路径。Python 内核保留变量，而 Auto 对 SDK 的工作区外读写和命令直接放行；原生 Python 也运行在无沙箱进程中。前两项缺口即使修好，这个限制依旧存在。工作区 rewind 可以恢复受跟踪的本地改动；一次已发送的消息或已完成的远端操作，需要在动作发生前控制。[持久命名空间](../python/ptc_worker/runtime.py#L272) · [宿主策略](../zig/policy/policy.zig#L79) · [内核启动](../zig/ptc/bridge.zig#L117) · [回退范围](../zig/session/rewind.zig#L22)

**4. 长任务里，一句重要的用户限制可能先于任务消失。** reviewer 从当前内存 history 选取用户原话。压缩保留了磁盘会话记录，但用模型生成的摘要替换内存 history，reviewer 又有意排除摘要。即使没有压缩，较早消息和长消息末尾也可能超过窗口。例如用户最先说“只做本地修改”，之后连续几轮讨论测试，审批时可能已经看不到这项限制。影响可能是多问一次，也可能是误放行。可从当前会话分支保留原始任务范围和后续用户修订，并标出缺失上下文；切勿把模型自己写的摘要当作新授权。[压缩](../zig/session/session.zig#L737) · [审查历史来源](../zig/session/session.zig#L773) · [消息选择与过滤](../zig/agent/reviewer.zig#L89)

**5. 当前界面和计量难以回答“Auto 值不值得开”。** 状态栏用绿色显示 Auto，“无沙箱”提示用于本应有沙箱但后端不可用的情形。主动选择 Auto 时，主模型会收到无沙箱说明，用户在常驻状态栏只见模式名。审查用量计入会话总量，自动放行时没有独立的决定记录。建议直接显示当前执行范围，并单独记录审查次数、耗时、token 和转人工原因；这些字段足以判断主要成本来自网络、模型判断还是操作本身。[状态栏](../src/components/StatusBar.tsx#L51) · [模型所见说明](../zig/harness/harness.zig#L114) · [用量入账](../zig/session/session.zig#L839) · [放行分支](../zig/session/session.zig#L994)

## 开源 agent 实际替用户审什么？

下面按一次真实授权来比较。仍用“修组件并跑测试”的例子，项目内写文件、运行本地测试、临时下载一个缺失依赖，是三个副作用不同的动作。产品都可能少弹窗，但决定由谁做、决定约束哪一次执行，差别很大。

| 项目与核对版本 | 自动判断的对象 | 普通动作与异常如何处理 | pylon 可借鉴的部分 |
| --- | --- | --- | --- |
| Codex CLI · 0.173.0 | Guardian 审进入审批流程的具体动作，可以拿到命令、工作目录、补丁、目标主机或申请权限，以及经过筛选的会话证据 | 普通工作区操作通常在沙箱内完成。Auto-review 改变审批接收者；一次越界获批不会解除整个会话的沙箱。明确禁止的操作可直接拒绝，审核未完成通常阻止执行；输入超过预算时，允许人工审批的配置转交用户 | pylon 已能在发出宿主命令前获得目标和工作目录。把 reviewer 接在这里，就能审批一次依赖下载，同时让后面的 Python 继续在受限内核运行。[请求类型](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/ext/guardian-reviewer/src/approval_request.rs#L18) · [超预算回退测试](https://github.com/openai/codex/blob/fcff6f6317b59220fa4a928b10c8f75cc706960d/codex-rs/core/tests/suite/guardian_context_budget.rs#L765) · [审批文档](https://learn.chatgpt.com/docs/sandboxing/auto-review) |
| Qwen Code · 主干 d6a7128 | 对落入分类器的工具调用做两阶段判断。快速阶段放行的动作直接继续，初判要拦的才进入复核 | 普通工作区编辑、识别为只读的动作有免审路径，敏感配置例外。显式 ask 可以保留真人决定权。分类器区分策略拦截与服务不可用，并有人工回退 | 对参数清晰的专用工具做快速放行；对通用 Python 工具按名称放行，会把读文件与写文件视作同一种能力。先选对动作粒度，再考虑多加一轮推理。[分类器](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/classifier.ts#L136) · [上下文生成](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/packages/core/src/permissions/classifier-transcript.ts#L95) · [模式规则](https://github.com/QwenLM/qwen-code/blob/d6a7128438d7ab959c251e48837f1d09c105265a/docs/users/features/auto-mode.md#hard-rules-still-win) |
| Goose · 1.61.1 | 原生工具链的 smart_approve 先查工具授权与只读标注，对剩余候选另发分类请求，问“本次操作是否严格只读” | 分类器看候选请求 ID、工具名和参数；这个判断分支不依赖用户任务。不能确定只读的候选转人工。Goose 另有名为 auto 的模式，其权限检查器直接允许 | 判断“有无副作用”可以用较少上下文。判断“这次写入是否被用户授权”必须知道任务范围。两个问题值得在代码和测试中分开。[权限检查](https://github.com/aaif-goose/goose/blob/66a0e6ce7c1cbe7da735779adcbf2035144f2906/crates/goose/src/permission/permission_inspector.rs#L144) · [只读分类器](https://github.com/aaif-goose/goose/blob/66a0e6ce7c1cbe7da735779adcbf2035144f2906/crates/goose/src/permission/permission_judge.rs#L36) |
| OpenHands SDK · 1.66.0 | LLMSecurityAnalyzer 读取主模型随动作写入的风险标注；可选 ToolShield 会独立调用审查模型，结合动作参数和近期动作评分 | 宿主再用确认策略决定是否打断。显式配置 ConfirmRisky 时，默认 HIGH 和 UNKNOWN 交给人；裸 SDK 默认 NeverConfirm。这里描述 Python SDK 本地会话 | 把“评分”和“允许执行”分开，能解释为什么服务故障应转人工；同时说明文档里的“LLM 审查”可能指不同组件。[自评实现](https://github.com/OpenHands/software-agent-sdk/blob/8d806dc2013070807f9666785c4e3f463ea1708a/openhands-sdk/openhands/sdk/security/llm_analyzer.py#L10) · [独立审查](https://github.com/OpenHands/software-agent-sdk/blob/8d806dc2013070807f9666785c4e3f463ea1708a/openhands-sdk/openhands/sdk/security/toolshield_llm_analyzer.py#L429) · [确认策略](https://github.com/OpenHands/software-agent-sdk/blob/8d806dc2013070807f9666785c4e3f463ea1708a/openhands-sdk/openhands/sdk/security/confirmation_policy.py#L43) · [SDK 默认值](https://github.com/OpenHands/software-agent-sdk/blob/8d806dc2013070807f9666785c4e3f463ea1708a/openhands-sdk/openhands/sdk/conversation/state.py#L182) |

另外三个开源项目说明了“自动审批”这个名字还有几种不同含义。

- **Gemini CLI v0.72.0** 有默认关闭的 Conseca。它根据用户请求和工具声明生成策略，再用模型核对实际工具名和参数。已有规则要求询问时，checker 的允许意见不能替用户批准；规则原本允许时，checker 可以收紧。内部模型调用出错会沿用原决定，外层 runner 超时则拒绝。它更适合拿来设计第二道检查。[注册条件](https://github.com/google-gemini/gemini-cli/blob/6b254d01e029c1e5bef86cd321f8abdd762e577f/packages/core/src/config/config.ts#L1334) · [决策合并](https://github.com/google-gemini/gemini-cli/blob/6b254d01e029c1e5bef86cd321f8abdd762e577f/packages/core/src/policy/policy-engine.ts#L1163) · [模型调用失败](https://github.com/google-gemini/gemini-cli/blob/6b254d01e029c1e5bef86cd321f8abdd762e577f/packages/core/src/safety/conseca/policy-enforcer.ts#L88) · [外层超时](https://github.com/google-gemini/gemini-cli/blob/6b254d01e029c1e5bef86cd321f8abdd762e577f/packages/core/src/safety/checker-runner.ts#L100)
- **OpenCode v2.4.3** 在 shell 启动前等待权限决定，配置明确拒绝时直接结束。内置的 `permission.evaluate` 插件接口允许对其余请求给出允许、询问或拒绝。官方有读取会话、调用独立模型的插件示例，用户需安装相应插件才有这一层。这个设计适合需要让使用方替换审查器的产品。[服务端授权顺序](https://github.com/anomalyco/opencode/blob/4e517ca4987fd57daffef1b47dd16c31c165b114/packages/core/src/permission.ts#L210) · [模型审查插件示例](https://github.com/anomalyco/opencode/blob/4e517ca4987fd57daffef1b47dd16c31c165b114/services/site/src/docs/content/build/plugins/server.mdx#L1750)
- **Cline VS Code v4.1.28** 的当前命令执行路径按用户选择的命令类别授权。该版本文档仍描述模型填写 `requires_approval`；但 `run_commands` 对模型暴露的参数和实际授权回调显示，该路径读的是用户开关，默认关闭。这是预授权的实例，不能据此推断每条命令经过独立审查。[文档说法](https://github.com/cline/cline/blob/cbc7d1419a74464c622117a740fdfe87a5e0a7b2/docs/features/auto-approve.mdx#L49) · [工具参数](https://github.com/cline/cline/blob/cbc7d1419a74464c622117a740fdfe87a5e0a7b2/sdk/packages/core/src/extensions/tools/schemas.ts#L149) · [授权回调](https://github.com/cline/cline/blob/cbc7d1419a74464c622117a740fdfe87a5e0a7b2/apps/vscode/src/sdk/sdk-tool-policies.ts#L43) · [默认值测试](https://github.com/cline/cline/blob/cbc7d1419a74464c622117a740fdfe87a5e0a7b2/apps/vscode/src/sdk/sdk-tool-policies.test.ts#L5)

**与整段 Python 最接近的参照来自 Claude Code。** 实验性 Code Mode 让模型写 JavaScript，将查找、改动和测试合在一段程序里。Auto 可以在执行前审整段，官方也明确写出分类器看不到运行时才算出的路径。宿主仍可在内部工具调用上应用 ask、deny 或 hook。启用的 shell 沙箱约束 shell 命令；JavaScript 自身及文件、Web、MCP 调用还有各自的执行边界。对 pylon 的启示是，可以保留“一次审一段”的交互，同时对能准确识别的实际动作保留控制点。[Code Mode 的权限与沙箱](https://code.claude.com/docs/en/code-mode#permission-checks)

**为什么没有把竞品的拦截率拿来给 pylon 打分？** OpenAI 在自身部署报告中按进入沙箱外审批的流量统计通过率，并另用构造样本评估危险动作召回。独立团队 2026 年 11 月的预印本则按任务参考答案给操作目标标注授权范围。在其 132 个原请求缺少相关权限条件的越界动作子集中，补写明确条件后，三个系统的误放行率区间从 67%–92% 降至 8%–26%。分母、任务和授权依据都不同。对 pylon，更可检验的命题是，在相同用户请求、相同动作下，补充准确的目标与原始约束，是否比单纯换模型更有帮助。[OpenAI 的评估口径](https://openai.com/safety-alignment/auto-review/) · [原始研究与实验方法](https://arxiv.org/abs/2611.39420)

## 对 pylon 的改进顺序

| 顺序 | 建议 | 验收方式 |
| --- | --- | --- |
| 先修审批完整性 | 让 reviewer 看见将要执行的完整 cell。超出输入预算时拆分或转人工。人工弹窗提供全文，状态栏写清“无沙箱 · 逐段审查” | 用普通多行脚本检查审查输入、人工展开和最终执行文本是否一致；界面单测覆盖折叠、展开和拒绝 |
| 同时修输入来源 | 在入口区分“用户主动执行”和“收到的委派任务”。后者固定进入子模型循环，只引用根用户授予的权限 | 正常委派和外部文本形成的委派都走预期分支，真人主动执行保留原交互 |
| 下一步验证日常 Auto 的边界 | 让持久 Python 内核沿用工作区沙箱。工作区内的编辑、构建和测试沿用已有策略；daemon 在需要扩大范围时，将已解析的具体文件操作或命令交给 reviewer。审查拒绝则回到模型，审查服务不可用则交给用户。遇到机器无可用沙箱要明确显示，并保留逐次人工决定 | 项目内修改和本地测试可完成；一次获准的沙箱外操作结束后，下一 cell 仍受原沙箱约束。原生 Python 访问受限时让模型收到真实错误；确需越界时使用宿主已有的申请路径 |
| 用真实任务决定后续投入 | 先验证原始任务范围能跨轮次、压缩和用户修订正确传递。按本地任务记录自动、拒绝、不可用和人工结果，有证据后再决定是否引入快模型或两阶段审查 | 对同一批带人工标签的动作比较误放行、误拦、每任务人工中断数、reviewer 请求次数、token 和 P50/P95 耗时。分开统计“策略拦截”和“服务故障”；先取基线，再定阈值 |

第三项会改变 Auto 的产品语义，需要独立决策。现有的沙箱、命令规划和审批队列都能复用。**只改沙箱映射并不足够**。策略里仍然有针对 Auto 的工作区外写入和沙箱外命令放行分支，需要同步调整。网络依赖安装可能包含多个步骤，一次给宿主命令的授权也覆盖该命令自身的副作用。试点应该先比较“本地测试可直接完成”和“确需下载依赖”两类实际任务，再决定适合默认开启的范围。[沙箱映射](../zig/sandbox/sandbox.zig#L19) · [权限策略](../zig/policy/policy.zig#L79) · [命令规划与已解析参数](../zig/ptc/tools.zig#L426)

## 验证范围与证据索引

本次在 macOS arm64 重建 pylond，使用 Zig 0.16.0、Bun 1.4.2 和 Python 3.12.16（含 dill）核验，系统探测到 Seatbelt。Zig **35/35**，Python **17/17**，Bun 的 daemon E2E 与 TUI 测试 **42/42**。Auto E2E 实际启动 daemon 和内核，验证允许、拦截理由、子任务身份、无效回复转人工及回退后继续审查。它用固定标记驱动 mock Responses API；此次没有真实 reviewer 的准确率、延迟或费用数据，也没有在 Linux 上运行。审批文本不完整、压缩后原话缺失和委派入口共用，是沿源码确认的行为；未把它们记作已发生的用户事故。[Mock 决策](../tests/e2e_daemon.test.ts#L64) · [Auto E2E](../tests/e2e_daemon.test.ts#L944) · [策略单测](../zig/policy/policy.zig#L221) · [回退弹窗测试](../tests/ui_layout.test.tsx#L787)

- **本仓库。** 旧权限调研曾建议推迟分类器，当作设计历史阅读。当前分支已实现 reviewer 和 OS 沙箱，两者在 Auto 下的组合以本次核对的执行代码为准。[此前调研](./编码%20Agent%20权限模式调研.md) · [现行设计表](../docs/DESIGN.md#L108)
- **开源实现。** 表中链接固定到核对的发布版或主干提交，适用于对应执行入口。SDK 默认值、宿主应用配置和厂商托管行为需要分别判断。
- **产品与评测。** Claude Code 提供按程序审批的直接产品对照。独立预印本和厂商工程报告用于理解各自评测的样本与分母；pylon 的可靠性仍要用 pylon 的任务测量。
