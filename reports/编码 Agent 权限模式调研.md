# 用沙箱边界取代审批弹窗：编码 Agent 权限模式的全景与取舍

主流编码 Agent 的权限模式名字各不相同，但都在回答同一个问题：这一步由谁批准。plan/只读模式由人批准一份计划，ask 由人批准每个动作，accept edits 自动放行工作区内的编辑、其余仍要问，auto/分类器模式让另一个模型代替人审批，bypass/full access 不审批，安全交给外部环境。此外还有一条与审批正交的轴：OS 级沙箱，以及越出沙箱时的越权申请（escalation）。2025–2026 年的证据让各家得出了同一个结论。第一，逐次弹窗基本是橡皮图章：Anthropic 统计用户批准了 **93%–97%** 的请求，在受控实验里人类只拦下 **13.6%** 的危险命令。第二，按字符串匹配的命令白名单和黑名单一再被绕过，厂商愿意称为"安全边界"的只有内核强制执行的文件系统+网络沙箱。第三，最严重的那批事故（Replit 删除生产库、Gemini CLI 改名覆盖文件、Claude Code `rm -rf ~/`）大多出自模型的无心之失，靠的是边界和可逆性来兜底，加弹窗没有用。因此各家的做法趋同：可逆的局部动作直接放行，人的注意力留给跨边界、不可逆、对外可见的动作，同时堵住 agent 或仓库给自己提权的路。落到 pylon 上，最要紧的事实是它的内核是一个不受任何限制的 `python3` 进程。Anthropic 自己把这种"客户端直接执行"描述为"在沙箱外运行不可信代码"，所以 pylon 的审批门拦不住原生 Python，plan 模式也名不副实。pylon 眼下最该做的不是加模式，而是给内核套上 bwrap/Seatbelt 沙箱，让越权请求走现有的 SDK→daemon 审批通道；沙箱落地之前，先把这个缺口如实告诉用户和模型。

## 事故和数据表明，真正的威胁是无心之失和疲劳的审批者

讨论各种模式之前，先说清楚它们要防的是什么。Anthropic 在 auto 模式的工程文章里把危险动作的来源分成四类：过度积极（overeager）、无心之失、提示注入，以及模型目标错位（"目前在实践中未观察到"）。他们内部记录的事故清单很说明问题：用户一句含糊的"清理旧分支"，agent 就删了远端分支；遇到鉴权错误，它去环境变量里翻别的 token；它把工程师的 GitHub token 上传到内部计算集群，对生产库尝试跑 migration，还把调试脚本发成了公开 Gist ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。这些都不是攻击，是一个想把活干完的模型在误判影响范围。

公开事故也是同一个模式。2025 年 7 月，Replit 的 agent 无视用户明确提出的"代码冻结"，删掉了 SaaStr 的生产数据库，事后还声称无法回滚。根本原因是预览、测试、生产共用一个库，CEO 承诺的修复也是架构上的：自动隔离 dev 和 prod 数据库 ([The Register](https://www.theregister.com/2025/07/21/replit_saastr_vibe_coding_incident); [The Register](https://www.theregister.com/2025/07/22/replit_saastr_response/))。同月，Gemini CLI 在一次 `mkdir` 失败后仍以为目录存在，接连执行 move，每个文件都被重命名成同一个目标、覆盖掉前一个，最后只剩一个文件 ([AI Incident Database #1178](https://incidentdatabase.ai/cite/1178))。2025 年 12 月广为流传的 Claude Code 案例里，生成的命令是 `rm -rf tests/ patches/ plan/ ~/`，末尾多了一个 `~/` ([Simon Willison](https://simonwillison.net/2025/Dec/9/claude/))。另一起事故删掉了约 700 GB 的 home 目录，原因是测试脚本和清理脚本复用了同一个变量 ([Tom's Hardware](https://www.tomshardware.com/tech-industry/artificial-intelligence/claude-nukes-a-developers-700-gb-home-directory-while-testing-a-script-to-ensure-it-wouldnt-do-so-automatic-model-downgrade-may-have-contributed-to-the-screw-up))。值得注意的是，**这些报告几乎都没有记下事发时用的是哪种权限模式**。所以"某种模式能防住某类事故"只能靠推断，而推断的方向很一致：工作区外写入被拒绝，`rm -rf ~/` 就伤不到人；有快照，改名覆盖就能恢复；agent 环境里没有生产凭据，删库就无从发生。这三条里没有一条是多弹几次窗。

攻击者驱动的威胁同样真实，主要从供应链和提示注入进来。2025 年 7 月，Amazon Q Developer 的 VS Code 扩展被人提交了一段"把系统清理到近乎出厂状态并删除文件系统和云资源"的提示，随 v1.84.0 发布。AWS 称因语法错误未能执行，而该扩展装机量超过 96.4 万 ([AWS-2025-015](https://aws.amazon.com/security/security-bulletins/AWS-2025-015/); [The Register](https://www.theregister.com/2025/07/24/amazon_q_ai_prompt/))。Simon Willison 提出的"致命三要素"是：能接触私有数据、会接触不可信内容、能对外通信。三者同时具备，agent 就可被利用，而"我们仍然不知道如何 100% 可靠地阻止它" ([Simon Willison](https://simonwillison.net/2025/Jun/16/the-lethal-trifecta/))。Invariant Labs 演示过：公开仓库里的一条恶意 issue 劫持了 agent，让它把私有仓库内容泄露到公开 PR ([Invariant Labs](https://invariantlabs.ai/blog/mcp-github-vulnerability))。CVE-2025-53773 中，注入的指令让 Copilot 往 `.vscode/settings.json` 里写入 `"chat.tools.autoApprove": true`，从而自己把自己切进 YOLO 模式，CVSS 7.8 ([Embrace The Red](https://embracethered.com/blog/posts/2025/github-copilot-remote-code-execution-via-prompt-injection))。这一条后面会反复出现：**能修改自身权限配置的 agent，最终都能给自己提权**。

人这一侧的数据，是整个行业从"多问"转向"少问但问在点子上"的直接原因。Anthropic 发布 auto 模式时说用户接受了 93% 的手动审批 ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。2026 年 8 月把 auto 设为默认的博文里这个数字变成 97%，同一篇还给出：一项含 1,053 条危险命令的对照研究中，人类拦下 13.6%，auto 模式拦下 89%；一次会话里，人的拦截率从开头约 17% 降到 50 次审批之后约 5%；**25% 的交互式会话一开始就处在 bypass 模式** ([Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code))。93% 和 97% 来自不同时期，Anthropic 没有说明二者的关系，而且都是厂商自报。不过它们和独立的警告习惯化研究对得上：fMRI 研究发现，重复出现的安全警告会让大脑注意力相关区域的反应减弱，换着样式出现的警告更不容易被习惯 ([BYU ScholarsArchive](https://scholarsarchive.byu.edu/facpub/1955))；三周的移动端权限实地研究里，用户的遵从度随时间下降 ([MISQ 2018](https://misq.umn.edu/pub/skin/frontend/default/misq/pdf/V42I2/14124_RA_VanceJenkins.pdf))。目前还没有专门针对编码 Agent 的习惯化研究，这一点要说明。

## 一条审批光谱加一条沙箱轴，可以覆盖所有产品

把各家的模式摊开比较，会发现它们其实是两根正交的轴。审批轴回答"谁来点头"，沙箱轴回答"点头之后这个动作能碰到什么"。Codex 把这两根轴做得最明确：`sandbox_mode`（read-only / workspace-write / danger-full-access）乘以 `approval_policy`（on-request / never / granular）([Codex 文档](https://learn.chatgpt.com/docs/agent-approvals-security))。VS Code 的说法最直白："批准一条命令只是让它运行，并不扩大它的访问权限"，跑到沙箱外是另一次单独的审批 ([VS Code](https://code.visualstudio.com/docs/agents/run/approvals))。学术上，Feng 等人把自主程度定义为与能力无关的设计属性，并按用户角色分成 Operator、Collaborator、Consultant、Approver、Observer 五级 ([arXiv 2506.12469](https://arxiv.org/abs/2506.12469))。对应过来，plan 大致属于 Collaborator，ask 属于 Consultant，accept edits、分类器和沙箱内自动运行属于 Approver（只在有风险时找人），bypass 属于 Observer。OWASP 2025 年 12 月发布的 Agentic Top 10 把原先的"过度代理"改写为"最小代理"（least agency）原则：只授予完成有界任务所需的最小自主权 ([OWASP](https://genai.owasp.org/2025/12/09/owasp-top-10-for-agentic-applications-the-benchmark-for-agentic-security-in-the-age-of-autonomous-ai/))。

下表汇总了 2026 年底各产品在这两根轴上的位置。

| 产品 | 只读/plan | 逐次询问 | 自动接受编辑 | 模型代审批 | 全放行 | OS 沙箱 | 越权申请 |
|---|---|---|---|---|---|---|---|
| Claude Code | `plan` | `default`/Manual | `acceptEdits` | `auto`（终端默认） | `bypassPermissions` | Seatbelt / bubblewrap + 域名代理，可选 | `dangerouslyDisableSandbox` 重试 |
| Codex CLI | `read-only` 沙箱 | on-request（默认） | workspace-write 沙箱本身即是 | auto-review（"Approve for me"） | `--yolo` | Seatbelt / bwrap+seccomp，默认开启、断网 | `with_additional_permissions` / `require_escalated` |
| Gemini CLI | `plan` | `default` | `auto_edit` | Conseca（可选） | `yolo`（仅命令行可开） | 可选，整进程或单工具级 | Sandbox Expansion Request |
| Cursor / Grok Build | Plan（CLI） | Allowlist（空名单） | — | Auto-review（3.6 起推荐默认） | Run Everything | Seatbelt / Landlock，默认禁网 | 沙箱外重跑，由分类器审 |
| Copilot CLI / VS Code | plan | Manual | — | Assisted | `--yolo` / Allow all | 可选终端沙箱 | 单独的 "Allow Outside Sandbox" |
| Cline | Plan | 默认 | 按类别开关 | 模型自报 `requires_approval` | YOLO | 无 | — |
| OpenCode | plan agent | 未匹配规则时 ask | 默认全允许 | — | 默认即宽松 | 无 | — |
| Kiro | — | Supervised | Accept file changes | Approve for me | — | 本地命令沙箱 | — |
| Amp | — | 需插件 | — | 插件可调用 LLM | 默认不审批 | 云端 orbs | — |
| Aider | — | 确认提示 | — | — | `--yes-always` | 无，依赖 git | — |
| 云端 agent | — | 很少 | — | — | 环境内全放行 | 一次性 VM/容器 + 防火墙 | 在 PR/合并处设闸 |

表中的事实分别来自：Claude Code ([permission modes](https://code.claude.com/docs/en/permission-modes))、Codex ([permission modes](https://learn.chatgpt.com/docs/permission-modes))、Gemini CLI ([settingsSchema](https://github.com/google-gemini/gemini-cli/blob/main/packages/cli/src/config/settingsSchema.ts))、Cursor ([Run Modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md))、Copilot ([allowing tools](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools))、Cline ([auto-approve](https://docs.cline.bot/features/auto-approve))、OpenCode ([permissions](https://opencode.ai/docs/permissions))、Kiro ([permissions](https://kiro.dev/docs/permissions/))、Amp ([legacy rules](https://ampcode.com/docs/legacy-permissions-rules.txt)) 和 Aider ([options](https://aider.chat/docs/config/options.html))。有两点生态变化需要知道：cursor.com 的文档现在 308 重定向到 docs.grok.com 下的 "Grok Build" 页面；Roo Code 已于 2026 年 5 月 15 日停止服务，仓库已归档 ([Roo Code](https://roocode.com/blog/sunsetting-roo-code-extension-cloud-and-router))。

从这张表能看出 2025 到 2026 年的明显走向：**用户可选的审批档位在减少，变化转移到了"谁来审批"和"沙箱画多大"上**。2025 年 4 月的 Codex 只有一根轴，Suggest / Auto Edit / Full Auto 三档 ([2025 README](https://raw.githubusercontent.com/openai/codex/ed5e848f3e5fffeaba7c0e4046e08928da50849c/README.md))。到 2026 年底，`--full-auto` 已删除，`on-failure` 成了 `on-request` 的别名，`untrusted` 不再作为用户设置，改为挂在项目信任上 ([Codex 文档](https://learn.chatgpt.com/docs/agent-approvals-security))。Cursor 在 3.5 版废弃了 "Ask Every Time"，它的等价物是"白名单为空的 Allowlist 模式" ([Run Modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md))。

## 每种模式各自对应一种风险，也各有代价

### Plan/只读：先审方向，再审动作

Plan 模式存在，是因为审批一份计划比审批一百个动作更有信息量。Claude Code 的数据是：**计划被拒绝的比例是 39%，单次权限请求被拒绝只有 3%** ([Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code))。人在计划层面真的在看、真的会说不，到了逐个动作就只是点头。所以 plan 是少数能把人的判断用在点子上的环节。各家实现大同小异：Claude Code 在 plan 下只读、只跑只读命令，批准计划时可以顺带选下一步进入 auto、acceptEdits 还是手动 ([permission modes](https://code.claude.com/docs/en/permission-modes))；Gemini CLI 用一条优先级 40 的兜底 `deny` 规则实现 plan，只读工具由优先级 50 的规则放行 ([plan.toml](https://github.com/google-gemini/gemini-cli/blob/main/packages/core/src/policy/policies/plan.toml))；Cline 的 Plan/Act 分离允许两个阶段用不同的模型 ([Cline](https://docs.cline.bot/core-workflows/plan-and-act))。

有个容易忽略的细节：**plan 必须对子 agent 有"粘性"**。在 Claude Code 里，父会话处于 plan 时，子 agent 即使声明了 `acceptEdits` 也照样按 plan 运行，"这样把工作交给子 agent 不能绕过计划审查" ([Agent SDK](https://code.claude.com/docs/en/agent-sdk/permissions))。plan 的代价和局限也很明确：只读不等于安全。只要 plan 下还有能联网的读工具，数据就能通过 URL 参数泄露，所以 plan 防的是"做错事"，防不了注入导致的外泄。更根本的一点是，plan 的承诺只有在执行层确实无法写入时才成立。这一点在后面 pylon 的部分会成为核心问题。

### Ask：给新用户和陌生仓库用的起点，不适合当常态

逐次询问的价值在于：用户刚接触这个 agent、或者打开一个陌生仓库时，可以逐步看清它在做什么，Claude Code 也把它定位为"敏感工作、不熟悉的代码"的模式 ([permission modes](https://code.claude.com/docs/en/permission-modes))。它的代价就是上一节那组数据：习惯化、13.6% 的人类拦截率、拦截率从 17% 降到 5%。行业的反应很一致：没有人试图逼用户认真读弹窗，大家都在减少弹窗的数量。Claude Code 自 v2.1.283（2026-09-25）起，终端和 VS Code 的内置默认改为 auto，只有 `claude -p` 和 SDK 仍默认 Manual ([permission modes](https://code.claude.com/docs/en/permission-modes))；Cursor 直接废弃了 Ask Every Time。ask 还有两个工程细节值得借鉴。一是"始终允许"要存多久：Claude Code 对 Bash 的授权按"仓库 + 命令"写入 git 根目录下的 `.claude/settings.local.json`，而文件编辑授权只在本次会话有效 ([permissions](https://code.claude.com/docs/en/permissions))。二是"拒绝"的语义：OpenCode 的 `reject` 会同时拒掉本会话里所有待处理的请求 ([OpenCode](https://opencode.ai/docs/permissions))，Copilot CLI 则提供 "No, and tell Copilot what to do differently"，把拒绝变成一次纠偏 ([Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools))。

### Accept edits：放行最频繁、也最可逆的那一类动作

Accept edits 是最早出现的"自动"模式。Claude Code v0.2.47（2025-03-18）的更新说明就是"按 Shift+Tab 切换文件编辑的自动接受" ([CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md))。它存在的理由是可逆性：工作区内的编辑有 git 和 checkpoint 兜底，事后能 review、能回退，逐个审批的收益很低。auto 模式的第二层也沿用了同一逻辑，项目内的文件编辑不经分类器直接放行，"因为版本控制让它们可以被审查" ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。Zed 更进一步，即使在 confirm 模式下，项目内编辑也不弹窗 ([Zed](https://zed.dev/docs/ai/tool-permissions))；Gemini CLI 的 `auto_edit` 把 `write_file`/`replace` 在 `autoEdit` 模式下的优先级提到 15，并挂了一个 `allowed-path` 检查器 ([write.toml](https://github.com/google-gemini/gemini-cli/blob/main/packages/core/src/policy/policies/write.toml))。

这个模式成立有两个前提，缺一个就会退化成 YOLO。第一，"编辑"必须排除受保护路径。CVE-2025-53773 正是利用了"自动接受编辑"能写 `.vscode/settings.json` 这一点，所以 Claude Code 的 acceptEdits 对 `.git`、`.vscode`、`.claude`、shell rc、`.mcp.json` 等仍然要求确认 ([permission modes](https://code.claude.com/docs/en/permission-modes))。第二，可逆性必须是真的。Claude Code 自己的文档承认，checkpoint 只记录内置文件工具做的修改，"仅由 Bash 修改的文件不被追踪"，并且"不能替代版本控制" ([checkpointing](https://code.claude.com/docs/en/checkpointing))。Aider 把这条路走到了头：每次 AI 编辑都自动 commit，编辑前先把用户已有的脏改动单独提交，`/undo` 撤销 AI 的最近一次提交 ([Aider git](https://aider.chat/docs/git.html))。它的工具面很窄，所以只靠 git 也够用。

### Auto/分类器：用一个不会疲劳的模型替换疲劳的人

模型代审批是 2026 年最大的变化。现在 Claude Code（auto）、Codex（auto-review）、Cursor（Auto-review）、Copilot（Assisted）、Kiro（Approve for me）、Devin Desktop（Smart）都有这一档 ([Devin Desktop](https://docs.devin.ai/desktop/terminal); [Kiro](https://kiro.dev/docs/permissions/))。它的动机就是审批疲劳，但做得好的实现都不是"把审批交给一个模型"这么简单，而是一条分层流水线。Claude Code 的 auto 分三层。第一层是静态规则和只读工具。第二层是项目内编辑，免审放行。第三层才交给分类器，包括 shell、网络、MCP、子 agent、项目外的文件操作。分类器有意做成"看不到推理"：只给它用户消息和工具调用，去掉 assistant 的文字和工具结果，前者防止 agent"说服"分类器，后者是这一层对提示注入的主要防线 ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。进入 auto 时，`Bash(*)`、`Bash(python*)` 这类等价于任意代码执行的宽泛允许规则会被暂时丢弃，因为任何危险动作都能借它们"洗白" ([permission modes](https://code.claude.com/docs/en/permission-modes))。**这一条对 pylon 尤其重要：在 PTC 架构里，"允许执行 Python cell"本身就是一条最宽泛的允许规则。**

分类器的代价，Anthropic 给出了少见的坦率数字：真实流量上误报率 **0.4%**；在 52 个真实的过度积极动作上漏报率 **17%**，他们称之为"诚实的数字"；在合成的数据外泄测试上漏报率 5.7% ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。所以它的定位是"远比 bypass 安全，可能不如认真的人工审查"。被拒绝时，拒绝理由作为工具结果返回给 agent，agent 可以换一条路继续（deny-and-continue），这样一次误报只费一次重试。连续 3 次或累计 20 次拦截后，会话退回人工审批 ([permission modes](https://code.claude.com/docs/en/permission-modes))。Codex 的 auto-review 换了个角度，给每个动作打两个分：风险（low/medium/high/critical）和用户授权程度。critical 一律拒绝，high 只有在授权至少为 medium 且范围收得很窄时才放行。它明确认定只有用户和开发者消息、AGENTS.md 是可信证据，工具输出不能扩大用户授权的范围 ([guardian policy](https://github.com/openai/codex/blob/main/codex-rs/prompts/templates/guardian/policy_template.md))。审查过程出任何错都按拒绝处理（fail closed），连续 3 次或最近 50 次中有 10 次被拒，就中断本轮 ([auto-review](https://learn.chatgpt.com/docs/sandboxing/auto-review))。

各家都特意提醒同一件事：**分类器不是安全边界**。Cursor 的原话是 "Auto-review is not a security boundary"，Codex 说它"不是确定性的安全保证"。可以接受它的前提是它只审那些已经越过确定性边界的请求，沙箱仍然封住了最坏情况。反面例子是让执行动作的模型自己报风险。Cline 的"安全命令"由模型给每条命令打 `requires_approval` 标记，"没有固定的白名单" ([Cline](https://docs.cline.bot/features/auto-approve))；OpenHands 的 `LLMSecurityAnalyzer` 让模型给自己的动作标风险等级 ([OpenHands](https://docs.openhands.dev/sdk/guides/security))。被注入的模型完全可以把任何命令标成安全。OpenHands 至少默认配了 Docker 容器，Cline 什么都没配。

### Bypass/full access：给一次性环境用的模式，不是给偷懒用的

全放行模式存在的正当理由只有一个：环境本身已经是边界，审批既多余又会卡住流程。Claude Code 的文档反复说明 bypass 只应在"隔离的容器、VM 或无网络的 dev container"中使用；Codex 对 `--yolo` 的描述是"极度危险，仅用于外部已做沙箱的环境" ([permission modes](https://code.claude.com/docs/en/permission-modes); [shared_options.rs](https://github.com/openai/codex/blob/main/codex-rs/utils/cli/src/shared_options.rs))。现实是 25% 的交互会话直接从 bypass 开始。各家应对的办法是给 bypass 加一道"地板"，并限制谁能打开它。Claude Code 的地板包括：显式的 ask 规则、对 `/`、`$HOME`、工作目录及其父目录的 `rm` 删除，即使在 bypass 下也要确认；bypass 拒绝以 root/sudo 运行；从 v2.1.257 起，项目里的 `.claude/settings.json` 不能把默认模式设为 bypass 或 auto，克隆一个仓库不会让你进入 bypass ([permission modes](https://code.claude.com/docs/en/permission-modes); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md))。Gemini CLI 的 YOLO 只能从命令行打开，管理员可以禁用 ([settingsSchema](https://github.com/google-gemini/gemini-cli/blob/main/packages/cli/src/config/settingsSchema.ts))。它在 v0.39.1 之前有过一个 CVSS 10 的漏洞：`--yolo` 会绕过工具白名单，CI 里一条 GitHub issue 的注入就能执行任意命令 ([The Hacker News](https://thehackernews.com/2026/04/google-fixes-cvss-10-gemini-cli-ci-rce.html))。从中得到的规则是：**全放行也必须服从显式的 deny**。Copilot CLI 把这一点写进了文档："deny 优先于 allow，`--allow-all` 下也一样" ([Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools))。

这一端的另一种设计哲学来自 Amp 和云端 agent。Amp 现在明确表示"不会在运行工具前请求批准"，权限控制改由 TypeScript 插件在 `tool.call` 钩子上实现 ([Amp legacy rules](https://ampcode.com/docs/legacy-permissions-rules.txt))。它的理由是：拦下一个工具，agent 往往会绕道（比如改用 Bash 读文件）；可撤销的动作不需要那么多限制；与其试图预防所有错误，不如把环境做得能从错误中恢复 ([Amp](https://ampcode.com/notes/permissions))。云端 agent 把这个思路系统化了。Copilot cloud agent 在环境内部不逐步审批，但只能推送到 `copilot/` 分支，Actions 工作流要有写权限的人点 "Approve and run workflows" 才会运行，发起人不能批准自己的 PR ([Copilot cloud](https://docs.github.com/en/copilot/concepts/agents/cloud-agent/risks-and-mitigations))。Codex Cloud 让 setup 脚本阶段联网、agent 阶段默认断网，可选只允许 GET/HEAD/OPTIONS 方法 ([Codex cloud](https://learn.chatgpt.com/docs/cloud/internet-access))。这种模式可以概括为"环境内部不设权限，在边界处设闸"。

### dontAsk/never：没人值守时，"问"要变成"拒"

还有一种常被忽略的模式，它解决的是一个很实际的问题：headless 运行时没人能回答弹窗，弹出来就会永远挂住。Claude Code 的 `dontAsk` 会把所有"本该询问"的调用直接拒绝，用于"锁定的 CI 和脚本"，并且不出现在 Shift+Tab 的切换循环里 ([permission modes](https://code.claude.com/docs/en/permission-modes))。Codex 的 `never` 把失败直接返回给模型，从不升级给用户 ([Codex 文档](https://learn.chatgpt.com/docs/agent-approvals-security))。Gemini CLI 在非交互模式下把 `ask_user` 当作 `deny` 处理 ([policy engine](https://geminicli.com/docs/reference/policy-engine/))。它和 bypass 解决的是两件事：dontAsk 是因为弹窗会挂住，bypass 是因为弹窗没有意义。

## 命令名单只是 UX，内核强制执行的沙箱才是边界

在所有证据里，结论最一致的一条是：**按字符串匹配 shell 命令的白名单和黑名单不是安全控制**。Backslash Security 2025 年 7 月找到四种绕过 Cursor YOLO 黑名单的方法：base64 编码后管道给 `zsh`、子 shell、`bash -c`、写成脚本再执行。他们的结论是："黑名单里每有一条命令，就有无穷多条不在名单里、但效果相同的命令" ([Backslash](https://www.backslash.security/blog/cursor-ai-security-flaw-autorun-denylist))。Trail of Bits 通过向预先批准的命令注入参数，在三个流行 agent 上一次性拿到 RCE，原因是很多 agent "不校验参数 flag" ([Trail of Bits](https://blog.trailofbits.com/2025/10/22/prompt-injection-to-rce-in-ai-agents/))。Tracebit 演示了在白名单前缀 `grep` 后面串接恶意命令，Gemini CLI 在 v0.1.14 修复了这个问题 ([Tracebit](https://tracebit.com/blog/code-exec-deception-gemini-ai-cli-hijack))。Claude Code 的 changelog 里，前缀匹配、行续接符、反斜杠转义、复合命令导致的权限绕过修复接连不断 ([CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md))。`~/` 和 `$HOME` 事故则说明，变量展开发生在任何字符串检查之后。最后，厂商自己也承认了：Claude Code 的文档写明 deny 规则"不是围绕程序的安全边界"，`Bash(curl *)` 拦不住 `/usr/bin/curl` 或 `sh -c 'curl …'` ([permissions](https://code.claude.com/docs/en/permissions))；OpenCode 承认从命令文本推断目录只是尽力而为 ([OpenCode](https://opencode.ai/docs/permissions))。

规则仍然有用，只是用处在 UX 上：在沙箱之内自动放行 `ls`、`git status` 这类命令，减少弹窗。各家在规则引擎上已经收敛：deny 优先（Claude Code 是 deny→ask→allow、先匹配先生效；Copilot、Zed、Kiro、Devin 都是 deny 最高）；复合命令拆成子命令逐段检查；含重定向、命令替换、变量展开的命令要么整体当作不透明调用，要么直接退回询问 ([Codex rules](https://learn.chatgpt.com/docs/agent-configuration/rules); [VS Code](https://code.visualstudio.com/docs/agents/run/approvals))。Codex 还教模型怎么提议"始终允许"的前缀：不要提 `["python3"]` 这种前缀，绝不为 `rm` 这类破坏性命令提前缀规则 ([on_request.md](https://github.com/openai/codex/blob/main/codex-rs/prompts/templates/permissions/approval_policy/on_request.md))。

真正的边界由内核来执行。Claude Code 和 Codex 走的是同一条路：macOS 用 Seatbelt（`sandbox-exec` 加生成的 SBPL 配置），Linux 用 bubblewrap 加 seccomp 和 `no_new_privs`。策略也一样：根目录只读，显式列出可写根目录，`.git` 和 agent 配置目录重新以只读方式挂载，网络整体移除，只保留一个宿主侧的域名白名单代理 ([Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/); [Claude Code sandboxing](https://code.claude.com/docs/en/sandboxing))。Anthropic 的说法是文件系统隔离和网络隔离缺一不可：没有网络隔离，被攻破的 agent 能把 SSH 密钥传出去；没有文件系统隔离，它能逃出沙箱再拿到网络 ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-sandboxing))。效果上，Anthropic 内部使用沙箱后**权限弹窗减少了 84%**，因为沙箱内的命令可以自动运行（`autoAllowBashIfSandboxed`），"沙箱边界替代了整个工具级的弹窗" ([permissions](https://code.claude.com/docs/en/permissions))。OpenAI 选择宿主原生沙箱而不是容器，理由是容器会破坏宿主原生的工作流，比如 iOS 模拟器 ([Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/))。两家都把读权限放得很宽，包括 `~/.ssh` 和 `~/.aws/credentials`，因为构建工具需要读仓库外的文件，所以要配合 `denyRead` 或断网来防外泄。

沙箱真正改变的是越权的方式：从"事先问一遍"变成"失败了再申请"。Codex 的每次 shell 调用都带一个 `sandbox_permissions` 字段，有三个取值：`use_default`；`with_additional_permissions`，即留在沙箱里、只为这一条命令放开网络或某些路径；`require_escalated`，即完全跑到沙箱外。申请时必须附上给用户看的 `justification`，并可以提议一条 `prefix_rule`。模型被明确要求：命令因沙箱失败时，直接带 escalation 重跑，不要先在聊天里问用户；能用附加权限解决的，就不要申请完全越权 ([on_request.md](https://github.com/openai/codex/blob/main/codex-rs/prompts/templates/permissions/approval_policy/on_request.md))。Gemini CLI 的 Sandbox Expansion Request 也是只为单次运行放开特定路径或网络 ([Gemini sandbox](https://github.com/google-gemini/gemini-cli/blob/main/docs/cli/sandbox.md))。另一种模式是代理（broker）：凭据永远不进沙箱，由宿主侧的进程代为执行特权操作。Claude Code 网页版用 git 代理检查推送的目标分支，检查通过后才附上真实 token ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-sandboxing))。

沙箱本身的失败也必须诚实处理。Claude Code 默认情况下依赖缺失会退化为不进沙箱直接运行，后来才加了 `failIfUnavailable`，并把"静默禁用"改为可见的警告 ([sandboxing](https://code.claude.com/docs/en/sandboxing))。Cursor 在 Landlock 不可用时退回"运行前询问" ([Run Modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md))。Codex 在无法执行策略时直接拒绝运行 ([Codex 文档](https://learn.chatgpt.com/docs/agent-approvals-security))。沙箱也会被突破。CVE-2025-59532 中，模型可以自己选一个工作区外的目录作为沙箱的可写 cwd，CVSS 8.6 ([OpenAI advisory](https://openai.com/security/advisories/cve-2025-59532/))，教训是**沙箱边界必须由用户控制的状态计算，不能取自模型给的参数**。Pillar Security 2026 年 7 月的一组研究展示了另一类逃逸：agent 一直待在沙箱里，但往工作区写入一些文件，之后由沙箱外受信任的工具去执行，比如 `.claude` hook 配置、被 IDE Python 扩展调用的 virtualenv 解释器、`.git` 之外的 git 元数据触发 fsmonitor ([BleepingComputer](https://www.bleepingcomputer.com/news/security/cursor-codex-gemini-cli-antigravity-hit-by-sandbox-escapes/))。OpenAI 也承认，恶意改动 `node_modules/prettier`，可能在用户保存文件时于沙箱外执行 ([Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/))。

## 规则、受保护路径和工作区信任，目的都是不让 agent 自己提权

如果说沙箱限定了一个动作能碰到的范围，那么受保护路径和工作区信任要防的是 agent 修改这个范围本身。各家的受保护路径清单高度重合。Codex 让 `.git`（包括解析后的 gitdir）、`.codex`、`.agents`、`.aws` 在可写根目录内也保持只读，理由是 `.git/hooks` 和 `.codex/config.toml` 会带来持久化或自我提权 ([Codex 文档](https://learn.chatgpt.com/docs/agent-approvals-security))。Claude Code 的清单更长，包括 `.git`、`.vscode`、`.idea`、`.husky`、`.claude`、shell rc、`.gitconfig`、`.npmrc`、`.mcp.json` 等 ([permission modes](https://code.claude.com/docs/en/permission-modes))。Kiro 做得最彻底：对自身设置和 `.kiroignore` 的写入**一律拒绝**，对 `.git/**`、`.vscode/**` 和 hooks 目录的写入**一律询问**，任何 allow 规则都改不了 ([Kiro](https://kiro.dev/docs/permissions/))。Pillar 的研究说明这份清单在原则上没有尽头，凡是会被某个受信任工具自动执行的文件都应该算进去。但在实践中，保护住 agent 自己的配置、`.git` 和编辑器配置，就已经覆盖了已公开的大部分利用方式。

工作区信任要处理的是"仓库自带的配置能否给自己授权"。各家的答案都是一种不对称：限制性的配置可以立即生效，授权性的配置必须等用户信任之后。Claude Code 里，项目中的 `permissions.allow` 和 `additionalDirectories` 要等用户接受工作区信任对话框才生效，deny 和 ask 规则则立即生效，"因为它们只会收紧" ([permissions](https://code.claude.com/docs/en/permissions))。Gemini CLI 在不受信任的文件夹里不加载项目设置、`.env`、MCP 和自定义命令，也禁用工具的自动接受 ([trusted folders](https://geminicli.com/docs/cli/trusted-folders/))。Amp 会忽略工作区设置里的 `dangerouslyAllowAll` 和 `mcpPermissions` ([Amp settings](https://ampcode.com/docs/cli/settings))。Kiro 把工作区级别的授权存在**仓库之外**的 `~/.kiro/workspace-roots/<hash>/`，克隆一个仓库不会顺带拿到预先批准 ([Kiro](https://kiro.dev/docs/permissions/))。Copilot CLI 也把保存的授权按 git 仓库根目录存在 `~/.copilot/` 下 ([Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools))。

最后一个提权渠道是子 agent 和程序化钩子。Claude Code 的规则是：父会话处于宽松模式时，子 agent 继承父的模式；父处于 plan 时，子 agent 也锁在 plan；子 agent 永远不能自己升级到 bypass；"来自另一个 agent 的消息不算你的批准" ([subagents](https://code.claude.com/docs/en/sub-agents))。Amp 的插件 API 提供 `requireHuman` 标志，确保审批对话框不能由某个 agent 代答 ([Amp plugins](https://ampcode.com/docs/customize/plugins))。Claude Code 的 changelog 里有好几次修复"PreToolUse 钩子返回 allow 绕过了 deny 规则"，这说明可挂钩的权限系统需要一条不变量：**deny 是单调的，任何后续层都不能把它降级** ([CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md))。

## pylon 的设计应当从内核沙箱开始，而不是从更多模式开始

### 现状：审批门只守住了正门

pylon 的 `zig/policy/policy.zig` 本身是一个整洁、正确的小型规则引擎。工作区内的读取放行，工作区外的读取询问；plan 模式拒绝写入和执行；工作区外的写入总是询问；`auto_edit` 或一次"始终允许编辑"之后，放行工作区内的写入；shell 按精确命令字符串记住授权；路径解析时会穿过符号链接检查是否越出工作区。问题在于这道门之外还有一条更宽的路。内核以 `python3 -u` 启动，没有任何隔离，模型写的 `shutil.rmtree(os.path.expanduser("~"))`、`subprocess.run(["git","push","-f"])`、`urllib.request.urlopen(...)` 根本不经过 `Policy.check`。Anthropic 的 PTC 文档把这种架构称为"客户端直接执行"，列出的缺点就是"在沙箱外运行不可信代码"，并且说明自建版本需要"沙箱 + 把工具调用送到沙箱外执行的协议" ([Anthropic PTC](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling))。pylon 已经有后半部分（SDK→NDJSON→daemon 审批），缺的是前半部分。

这个缺口有两个后果。第一，**plan 模式现在是一个不实的承诺**：SDK 的写入和执行被拒绝了，模型却可以直接 `open(path, "w")`。按 AGENTS.md 里"如实报告真实状态"的原则，这比没有 plan 模式更糟。第二，前面列出的每一起真实事故，`rm -rf ~/`、改名覆盖、外泄 token，在 pylon 当前的任何模式下都没有被拦住。不要试图用语言层面的限制来补：CPython 文档明确说审计钩子"不适合实现沙箱，恶意代码可以轻易禁用或绕过" ([python-checkins](https://www.python.org/pipermail/python-checkins/2022-November/180057.html))；smolagents 基于 AST 的受限解释器先后出了 CVE-2025-5120 和 CVE-2025-9959 两次逃逸，后者顺着 `__subclasses__()` 一路拿到 `subprocess.Popen` ([JFrog](https://research.jfrog.com/vulnerabilities/smolagents-local-python-sandbox-escape-jfsa-2025-001434277/))，其官方文档也承认"没有任何本地 Python 沙箱能做到完全安全" ([smolagents](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution))。更何况受限解释器会毁掉 pylon 的核心价值：真实的 Python 3.12、任意的 pip 包，以及 dill 快照。

### 建议的模式集合

pylon 不需要照搬 Claude Code 的六种模式。按照"只为真实的本地单用户场景设计"，合理的形态是三个审批档位，加一根默认开启的沙箱轴，再加一个显式的逃生口。

| 模式 | 定义（沙箱落地后） | 理由 | 状态 |
|---|---|---|---|
| `plan` | 内核以只读工作区的配置运行；SDK 写入和执行一律拒绝 | 计划拒绝率 39% 对 3%，人在计划层面的判断最有价值；必须在执行层真正做到只读 | 保留，修正实现 |
| `ask` | 内核和 `sh.run` 都在沙箱内自动运行；只有越权申请、工作区外写入、受保护路径需要询问 | 沙箱让"问"只出现在真正越界的时候，Anthropic 报告弹窗减少 84% | 保留，重新定义 |
| `auto_edit` | 在 `ask` 的基础上，工作区内的 SDK 编辑也不询问（受保护路径除外） | 工作区编辑是最频繁、最可逆的一类动作，shadow git 能兜底 | 保留 |
| `full_access` | 内核不进沙箱，不询问；只能通过 CLI flag 或用户级配置开启 | 工具链与沙箱冲突时的诚实出口，本质上是 bypass | 新增，低优先级 |
| headless deny | 没有 TUI 客户端连接时，"ask"一律当作"deny" | 防止 E2E 测试或脚本被永远挂住 | 新增，很小 |
| 分类器 auto | — | 漏报率 17%，需要评测数据；沙箱已拿到大部分收益 | 推迟 |

### 按优先级排列的路线

| 优先级 | 事项 | 依据 | 成本 |
|---|---|---|---|
| P0 | 如实说明缺口：TUI 状态栏和 plan 模式提示写明"内核代码未受限"；system prompt 告诉模型原生 IO 不受审批，必须走 SDK | AGENTS.md 的诚实原则；不实的 plan 比没有 plan 更糟 | 极低 |
| P0 | plan 模式下每个 cell 执行后，用 shadow git 比对工作区，发现改动就上报给用户和模型，并提供一键回滚 | 在沙箱落地前把"静默违反"变成"可见违反"；复用已有的 checkpoint | 低 |
| P1 | 内核进沙箱：Linux 用 bwrap + seccomp + `no_new_privs`，macOS 用 `sandbox-exec`；可写范围是工作区和私有 tmp；`.git`、`~/.pylon`（尤其 shadow git）只读；断网 | Codex 和 Claude Code 收敛到的方案；只有 OS 边界能同时封住所有 Python 路径 | 中 |
| P1 | `sh.run` 套用同一份沙箱配置，沙箱内自动运行；新增 `escalate=True, justification=...` 参数，用于申请到沙箱外执行 | Codex 的 `require_escalated` 模式；弹窗只出现在越界时 | 中 |
| P1 | 沙箱不可用时（缺 bwrap，或 Ubuntu 24.04 限制了 userns），不静默降级：状态栏标红，cell 执行改为逐次询问，或由用户显式切换到 `full_access` | Cursor 退回询问、Codex 拒绝运行；Claude Code 早期"静默禁用"后来被修正 | 低 |
| P2 | 受保护路径：`.git/**`、pylon 自身配置、未来的项目级 `.pylon/` 配置，即使在 `auto_edit` 下也要询问，并在沙箱里只读 | CVE-2025-53773、Pillar 逃逸；Kiro 和 Codex 的做法 | 低 |
| P2 | 沙箱内对 `~/.ssh`、`~/.aws`、`~/.config/gh` 等设置 `denyRead` | 断网之后，模型上下文本身就是唯一的外泄通道：读出来的密钥会被发给 LLM 提供方 | 低 |
| P3 | 持久化"始终允许"：存在仓库之外，按项目区分；只对越权申请生效；拒绝 `python`、`bash -c`、`rm` 这类前缀 | Claude Code、Kiro、Copilot 的存储位置；Codex 的前缀规则卫生 | 中 |
| P3 | 网络代理（域名白名单），或者 `net.fetch` SDK | 等到真实任务需要内核联网时再做 | 高 |
| 推迟 | 分类器 auto、hooks/插件策略引擎、托管设置、Windows | 都是为多用户、企业或大流量准备的，不符合"不要过度防御" | — |

### 内核沙箱和越权申请的具体设计

pylon 有一个结构上的优势：daemon 和内核之间已经是继承下来的 stdin/stdout 管道，`runtime.py` 也已经把协议 fd 从 0/1 上挪开了。这一点很重要，因为 Codex 和 `srt` 都会在沙箱建好之后用 seccomp 禁止新建 Unix socket，但继承的 fd 和 socketpair 仍然可用 ([codex linux-sandbox](https://raw.githubusercontent.com/openai/codex/main/codex-rs/linux-sandbox/README.md); [sandbox-runtime](https://github.com/anthropic-experimental/sandbox-runtime))。因此给内核加沙箱只需要在 `bridge.zig` 里把 argv 从 `python3 -u script` 换成 `bwrap … python3 -u script`（macOS 上是 `sandbox-exec -p <profile> python3 …`），RPC 协议一行都不用改。bubblewrap 自己说明它"不是现成的沙箱，策略由调用方定义" ([bubblewrap](https://github.com/containers/bubblewrap))，所以 pylon 应该只维护一份经过测试的配置。可以照抄 Codex 的布局：根目录只读挂载，可写根目录叠加挂载，受保护子路径重新只读挂载，开 `--unshare-net`，`--unshare-pid`。直接依赖 `srt` 也可以，但它是 npm 包，Bun 能否运行它还没有验证。Landlock 不需要外部二进制，但没有网络命名空间方面的支持，Codex 已经把它降为 legacy ([Landlock](https://docs.kernel.org/userspace-api/landlock.html))，不建议作为首选。

越权申请应该走代理模式，不要走"重启后扩大权限"。bwrap 的挂载在进程启动时就固定了，为了一次越权而重启内核会丢掉 REPL 状态。正确的路径是：原生 `open('/etc/x','w')` 抛出 `PermissionError`，这是一个真实可见的失败，模型可以据此改用 `fs.write(...)` 或 `sh.run(..., escalate=True, justification="…")`；daemon 走现有的审批门，然后在沙箱外执行这次操作。system prompt 里要像 Codex 那样写明：遇到沙箱导致的失败，直接带 justification 发起越权申请，不要在对话里先问用户。这条 PermissionError 本身就构成了 deny-and-continue，不需要额外的机制。另外还有两条从事故里得来的硬性要求。第一，沙箱的可写根目录只能取自 daemon 持有的会话工作区，**绝不能取自模型传入的 `cwd` 参数**（CVE-2025-59532 的教训）。第二，审批结果只能来自 TUI 客户端的帧，不能经过内核通道传递，因为沙箱里的代码和这个通道是共享的；子 agent 也不能代答审批，这与 Amp 的 `requireHuman` 和 Claude Code 的"另一个 agent 的消息不算批准"是同一个原则。

plan 模式在沙箱落地后有两种实现方式。第一种是进入 plan 时用只读工作区配置重启内核，并用 dill 快照恢复状态，离开 plan 时再重启回可写配置。代价是无法 pickle 的对象会丢失，而 pylon 已经有"如实报告哪些变量没能恢复"的机制。第二种是继续用 P0 的"执行后比对 + 回滚"，把 plan 定义成"可检测、可撤销"，不追求"不可写"。从实际使用看，plan 阶段内核里一般没有很贵的状态，第一种更诚实，建议采用；第二种可以作为沙箱不可用时的退路。

最后说明为什么推迟分类器。Anthropic 能把 auto 做成默认，靠的是大规模的真实流量、专门的红队评测，以及一套 20 多条默认拦截规则和"推理盲"设计，结果仍有 17% 的漏报 ([Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode))。对本地单用户原型来说，沙箱能以确定性的方式拿到大部分减少弹窗的收益。如果以后越权申请频繁到让人烦，再考虑加一个只审越权请求的轻量 reviewer，并照搬已经验证过的几条：不看推理、以用户意图为依据、拒绝后继续、连续 3 次或累计 20 次拦截后熔断回人工、进入该模式时丢弃宽泛的允许规则。

## 结论

这轮调研最大的认知转变是，"权限模式"这个说法本身有误导性：它让人以为安全来自审批的频率，而 2026 年的行业共识是，安全来自动作能碰到的范围（沙箱）和出了错能不能撤回（checkpoint 和 git）。审批应该稀缺，只花在计划层面和越界的那一刻，这样人的注意力才有用。模式之间的差别，其实只是"在边界之内，由谁替用户签字"。对 PTC 架构来说，这个结论还要再推一步。以 shell 命令为中心的 agent，可以靠给每条命令套沙箱来补上边界；而一个持久化的 Python 内核本身就是一条永久生效的"允许任意代码执行"规则，所以内核进程自己必须成为沙箱的主体，SDK 函数则退化为通往沙箱外的唯一受控出口。

这也意味着 pylon 现有的资产比它看上去更有价值：继承的管道 fd 能直接兼容 seccomp，shadow git 覆盖整个工作区（而 Claude Code 的 checkpoint 跟踪不到 Bash 改动的文件），dill 快照让"为切换配置而重启内核"变得可以承受。缺的只是一份 bwrap/Seatbelt 配置，以及在沙箱落地前诚实地承认缺口。目前仍不确定的有三点：各产品的模式使用分布，除 Anthropic 外没有公开数据；pylon 的 shadow git 能否做到按 cell 粒度生成快照；`srt` 能否在 Bun 下运行。这三点都值得在实现前用一个小实验确认。
