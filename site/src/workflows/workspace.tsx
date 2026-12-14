import { Code as Example } from "../components/Blog"
import type { Workflow } from "./types"
import { Sequence } from "../figures/workflows"

function Sources({ paths }: { paths: string[] }) {
  return <p>实现与核对依据见 {paths.map((path, i) => <span key={path}>{i > 0 && " · "}<a href={`https://github.com/Maidang1/pylon/blob/main/${path}`}><code>{path}</code></a></span>)}。</p>
}

function Fields({ rows }: { rows: [string, string, string][] }) {
  return <div className="table-scroll"><table><thead><tr><th>入口或字段</th><th>位置与作用</th><th>生效与边界</th></tr></thead><tbody>{rows.map(([name, meaning, scope]) => <tr key={name}><td><code>{name}</code></td><td>{meaning}</td><td>{scope}</td></tr>)}</tbody></table></div>
}

export const workspace: Workflow = {
  slug: "workspace",
  title: "配置工作区权限、扩展、MCP 和审查流程",
  summary: "从五档权限和项目指令开始，配置技能、角色、Hooks、能力包及插件市场，再接入 MCP。用 Git 审查、Harness 改进和本地 trace 检查执行结果，并明确遥测与上传的授权范围。",
  sections: [
    { title: "选定工作区，找到配置与刷新入口", body: <>
      <p><code>pylon-agent --cwd /path/to/repo</code> 选择工作区。项目资源相对这个目录解析，用户资源位于 PYLON_HOME，默认 ~/.pylon。<a href="#tech/configuration">配置字典</a>可按文件查字段，本页说明配置如何进入发现、审批、模型上下文和执行流程。示例 JSON 应合并到对应文件，保留已有配置。</p>
      <Fields rows={[
        ["用户 config.json", "API、skills、hooks、mcpServers、重试、价格与上报目标等设置", "每类功能有独立读取逻辑，直接修改 API 字段后重启 daemon"],
        ["用户 settings.json", "模型路由、transport、autoRefine、harnessRefinements 等设置", "字段优先级按功能处理，模型路由与自动改进只接受用户范围"],
        ["项目 .pylon/settings.json", "项目技能可见性、兼容发现、hooks 和上报禁用项", "只改变已实现的项目设置，不能在此选择账号或授权遥测上传"],
        ["/reload", "发送 workspace.reload，刷新工作区资源和 MCP", "成功后 TUI 重读快捷键和主题，正在进行的模型步骤继续使用已准备请求"],
        ["/config resources / pylon-agent config", "控制技能、提示词和主题资源是否启用", "资源开关记录在 resources.json，/config 本身打开 API 编辑面板"],
      ]} />
      <Example>{`pylon-agent --cwd /path/to/repo
pylon-agent prompt --json
pylon-agent skills --json
pylon-agent config list --json

# TUI
/system-prompt
/skills
/hooks
/plugins
/mcp
/reload`}</Example>
      <p>提示词预览不会执行 Python 或发起模型请求。活跃上下文冻结系统提示前缀，资源刷新产生的技能、角色、MCP 与权限变化可通过后续通知送给模型。要重建整段静态项目指令，开始新会话或压缩当前窗口。</p>
      <Sources paths={["zig/daemon/dispatch_extensions.zig", "zig/engine/runtime.zig", "zig/engine/session/context_window.zig", "zig/clients/cli/resource_config.zig", "docs/launch-options.md", "docs/packages.md"]} />
    </> },
    { title: "五档权限与系统沙箱", body: <>
      <p>提示框按 Shift+Tab 切换权限，底栏显示当前档位。未附加会话时创建的根会话默认 ask，从已附加会话创建新会话时继承当前模式。<code>/plan 先分析需要修改的文件</code> 进入规划流程。原生 RPC 的 mode.set 可精确选择当前根会话的档位，子代理共用根审批入口。</p>
      <Example>{`pylon-agent rpc
{"type":"mode.set","payload":{"mode":"auto_edit"}}`}</Example>
      <div className="table-scroll"><table><thead><tr><th>模式</th><th>可用沙箱时的内核</th><th>宿主工具审批</th></tr></thead><tbody>
        <tr><td><code>plan</code></td><td>read_only，允许临时目录和内核快照目录</td><td>阻止 SDK 写入、越出只读沙箱的命令及非只读 MCP，沙箱内 Python 和命令可执行</td></tr>
        <tr><td><code>ask</code></td><td>workspace_write</td><td>SDK 修改需确认，沙箱外命令、工作区外写入与受保护 Git 写入需确认</td></tr>
        <tr><td><code>auto_edit</code></td><td>workspace_write</td><td>自动允许工作区内非受保护的 SDK 编辑，其余越界操作继续确认</td></tr>
        <tr><td><code>auto</code></td><td>workspace_write</td><td>沙箱内操作正常执行，越界操作和有副作用的 MCP 交给模型审批</td></tr>
        <tr><td><code>full_access</code></td><td>none</td><td>策略直接允许，仍受操作系统用户本身权限约束</td></tr>
      </tbody></table></div>
      <p>macOS 使用 sandbox-exec，Linux 使用 bubblewrap。daemon 启动时探测后端，失败报告 unavailable。沙箱禁止网络，限制写入，读取不限定在工作区。workspace_write 允许工作区及临时目录，保护工作区 .git。宿主路径检查解析符号链接与真实父目录。<code>PYLON_SANDBOX=off</code> 是 daemon 启动开关，会把后端视为不可用，重启后才改变。</p>
      <p>无沙箱时，ask 和 auto_edit 的模型 Python 单元需要审批，auto 审查整个单元。沙箱存在时，ask 的逐次编辑确认作用于 fs.write、edit 等宿主 SDK，原生 Python 与沙箱内 shell 仍按操作系统的 workspace_write 边界执行。MCP 进程和 Hooks 运行在内核沙箱之外，应同时检查各自配置来源。</p>
      <p>mode.set 立即更新根策略并让旧待审批请求失效，模式写入会话 journal 的 session_info 条目，索引随之更新。默认位置为 $PYLON_HOME/sessions/&lt;ID&gt;.jsonl 和 sessions/index.json，--session-dir 改变此存储目录，恢复会话时读取已存模式。普通 config.json 没有通用 permission_mode 或 sandbox_profile 持久字段，沙箱 profile 由模式与后端可用性计算。</p>
      <p>策略切换后，下次 Python 执行前比较内核 profile。只有 profile 改变才停止旧内核并按新沙箱启动，根内核尝试恢复快照，缺少 dill 或子内核导致变量丢失时会明确提示。ask、auto_edit、auto 在后端可用时共享 workspace_write，三者之间切换不因 profile 触发重启。</p>
      <Sources paths={["zig/core/protocol/frames.zig", "zig/engine/policy/policy.zig", "zig/engine/policy/sandbox/sandbox.zig", "zig/engine/session/approval_gate.zig", "zig/engine/session/journal.zig", "zig/engine/kernel/bridge.zig", "zig/daemon/dispatch_sessions.zig", "zig/daemon/main.zig", "tests/e2e_daemon.test.ts"]} />
    </> },
    { title: "一次审批覆盖什么，Auto 怎样决定", body: <>
      <p>确需越界时，模型可通过 <code>sh.run(command, escalate=True, justification="具体原因")</code> 申请。请求携带 effect、真实路径、命令、cwd、沙箱状态和理由进入 Policy.check，得到 allow、ask、deny 或 review。通过后执行工具，结果与审批事件进入会话记录。</p>
      <Sequence id="workspace-approval" n={1} lanes={["Python / MCP 工具", "Policy 与审批", "执行与会话记录"]} steps={[
        [0, 1, "工具类型、路径、命令和作用范围"], [1, 2, "规则允许，或完成用户／模型审批"], [2, 0, "执行结果与真实错误"],
      ]} caption="审批由根会话管理，子会话操作保留来源。权限切换后需要按新模式重评。" />
      <ul className="bullets">
        <li>允许本次只放行当前请求。工作区编辑选择持续允许会把 ask 升为本会话 auto_edit。工作区外写入和受保护目标只提供单次批准。</li>
        <li>持续允许 shell 记录规范化 cwd 与精确命令。持续允许 MCP 记录 server/tool，无沙箱 Python 的持续允许覆盖本会话后续单元。</li>
        <li>auto 审批读取真实用户消息和待执行动作，工具结果与助手说明不能构成授权。连续三次模型拒绝后交回人工，人工本次允许重置计数。审批模型不可用也回到人工，auto 的回答不会写入持续允许列表。</li>
        <li>TUI 展示路径、差异和越界理由，方向键与 Enter 决策，拒绝时可写反馈。<code>exec</code> 无交互运行会拒绝待确认操作，JSONL 控制器使用 approval.request 的 call_id 回答 approval.resolve。</li>
      </ul>
      <p><code>user.ask()</code> 用于收集问题答案，执行授权通过审批请求处理。权限切换或 MCP 连接更换后，旧决定不能直接授权新操作。持续允许记录保存在运行中根策略内，模式的 journal 持久化与这些内存记录分别处理。</p>
      <Sources paths={["zig/engine/session/approval_gate.zig", "zig/engine/agent/reviewer.zig", "zig/engine/policy/policy.zig", "zig/clients/tui/panel_ui.zig", "zig/clients/cli/streaming.zig", "zig/core/protocol/approval.zig"]} />
    </> },
    { title: "工作区指令、路径规则和模型专用提示", body: <>
      <p>组装顺序为用户目录的一份指令、用户 rules/、工作区根的一份指令及项目规则。每层按 AGENTS.override.md、AGENTS.md、CLAUDE.md、.claude/CLAUDE.md 选第一份非空文件。项目规则扫描 .pylon/rules/，随后 .claude/rules/，递归排序读取，共享 128 KiB 内容预算，跳过项进入 diagnostics。</p>
      <Example>{`# AGENTS.md
项目使用 TypeScript 和 React。
修改组件后检查键盘操作，并说明实际执行的验证。

# .claude/rules/react.md
---
paths:
  - "packages/ui/**/*.tsx"
---
保持受控表单状态一致，检查空值和加载状态。`}</Example>
      <p>示例分为两个文件。paths 规则先展示路径和选择器，模型处理匹配文件时按需读取正文。<code>harness.instructions_for("packages/ui")</code> 解析工作区内目录，由 packages 到 packages/ui 追加沿途指令，根指令不重复，兄弟目录不参与，每次调用重新读取文件。</p>
      <Example>{`pylon-agent prompt --json
pylon-agent --no-context-files --append-system-prompt "先检查验收标准" prompt --json

# $PYLON_HOME/model-prompts.toml
[[rule]]
match = ["responses/my-model-*", "another-model"]
files = ["guides/tool-use.md", "guides/tests.md"]`}</Example>
      <p>match 是大小写无关模型选择器模式，files 是用户目录内相对 Markdown 路径，按规则顺序追加并去重。解析或任一引用文件错误停用整个模型专用层并返回诊断。--system-prompt 改变基础指令，重复 --append-system-prompt 按顺序补充，--no-context-files 跳过自动项目指令发现。模型或 provider 变化会在下一步骤重建对应冻结前缀。</p>
      <Sources paths={["zig/engine/extensibility/harness/context.zig", "zig/engine/extensibility/harness/model_prompts.zig", "zig/engine/session/context_window.zig", "docs/workspace-customization.md", "docs/launch-options.md", "tests/launch_options.test.ts"]} />
    </> },
    { title: "提示模板、Skills 与可见性", body: <>
      <p>提示词放在 .pylon/prompts/NAME.md，技能放在 .pylon/skills/NAME/SKILL.md。个人目录提供 prompts/、skills/，项目还发现 .agents/skills/、.prime/agent/prompts/ 和启用兼容后的 Claude skills/commands。提示和命令文件直接放在各目录中。</p>
      <Example>{`# .pylon/prompts/review-change.md
---
description: 按验收条件审查改动
argument-hint: "[change] [criteria...]"
---
审查 $1，逐项验证 \${@:2}。

# 在 TUI 调用
/review-change "暗色主题" 对比度 键盘操作`}</Example>
      <p>模板支持从 1 开始的 $1、$2，全部参数 $@ 或 $ARGUMENTS，以及切片 <code>{'${@:start:length}'}</code>。Claude commands 的 $0 是第一个参数。带空格的参数用引号，替换结果按文字处理。</p>
      <Example>{`# .pylon/skills/ui-check/SKILL.md
---
name: ui-check
description: 检查组件交互与键盘行为
argument-hint: "[组件路径]"
context: inline
disable-model-invocation: false
user-invocable: true
---
先读取 $ARGUMENTS，记录步骤，再检查加载、空值和键盘行为。`}</Example>
      <Fields rows={[
        ["name / description / argument-hint", "技能标识、模型索引说明与参数提示", "发现时解析，/skills 展示诊断与来源"],
        ["context", "inline 在当前会话展开，fork 交给子会话执行", "默认 inline，执行仍走既有权限和子代理流程"],
        ["disable-model-invocation / user-invocable", "控制模型发现和用户手动调用", "初值 false / true，普通技能默认 auto，平铺提示词和命令默认 manual"],
        ["skills.visibility", "按完整名字或末尾 * 前缀设置 auto、manual、model、off", "会话覆盖项目，项目覆盖用户，再回到 frontmatter。完整名优先，前缀越长越优先"],
        ["skills.claude_compat", "Claude skills、commands、agents 及相应 hooks 兼容发现", "项目 .pylon/settings.json 优先于用户 config.json，默认 true"],
      ]} />
      <Example>{`{
  "skills": {
    "claude_compat": true,
    "visibility": { "ui-check": "auto", "release-*": "manual", "legacy": "off" }
  }
}`}</Example>
      <p>合并到用户 config.json 或项目 .pylon/settings.json。auto 对模型和用户可见，manual 只手动可见，model 只对模型可见，off 关闭。/skills 可调整 session、project、user 范围。显式 --skill PATH、--prompt-template PATH 先参与发现，同时传 --no-skills 或 --no-prompt-templates 仍有效。</p>
      <p>同名资源按先发现的有效条目取胜。显式路径后依次是个人资源、用户插件、项目资源、项目插件、内置技能，个人 Pylon skills 先于个人 prompts。被覆盖项保留 shadowed_by。与内置命令重名时用 <code>/skill:NAME</code>。当前 SKILL frontmatter 的 allowed-tools、hooks、model、agent 字段记录为忽略项，实际权限仍使用宿主策略。</p>
      <Sources paths={["zig/engine/extensibility/harness/skills.zig", "zig/daemon/dispatch_extensions.zig", "docs/workspace-customization.md", "tests/manage-cli.test.ts", "tests/package_resources.test.ts"]} />
    </> },
    { title: "Python 技能与静态 Agent 定义", body: <>
      <p>个人技能的 run.py 可通过 skills.run 显式执行。入口只对有效、未被覆盖、模型可见的个人 Pylon 技能开放。SDK 使用当前解释器的隔离模式、逐项参数和 sh.run 权限流程，从工作区启动。项目技能可在正文说明脚本如何经普通 shell 工具运行。</p>
      <Example>{`# $PYLON_HOME/skills/count-lines/run.py
import sys
from pathlib import Path
print(len(Path(sys.argv[1]).read_text().splitlines()))

# 模型 Python 单元内
result = skills.run("count-lines", "README.md")
print(result["exit_code"], result["stdout"])`}</Example>
      <p>个人 Python 包还有内核导入路径。有效技能同时含 pyproject.toml 与 src/包名/__init__.py 时，宿主在模型轮次前发送 load_skills，让内核导入一次。模块名将连字符转为下划线，保留已占用 SDK 名称，导入执行顶层 Python 代码。工作区、插件、Claude 目录、显式资源和 Factory CLI 不触发这项导入。Pylon 不安装依赖，失败显示真实异常并用 ImportError 占位，修复后重启内核再试。关闭可见性不会卸载已导入对象。</p>
      <Example>{`# .pylon/agents/auditor.md
---
name: auditor
description: 查阅改动与调用方，记录可验证的问题
model: team-reviewer
---
只检查分配的文件，报告路径、行号和具体失败场景。

# 模型 Python 单元内
result = await rlm.spawn("审查组件改动", agent="auditor", background=False)`}</Example>
      <p>Agent 从用户 agents/、兼容 ~/.claude/agents/、用户插件，再到项目 .pylon/agents/、.claude/agents/ 和项目插件发现。name 用于查找，description 进入索引，正文附加到子会话。显式 spawn model 优先于定义 model，再使用 subagent_model 和继承模型。tools 字段可解析为元数据，当前启动路径没有将其转成工具白名单。子代理仍使用根会话审批和已有写入范围约束。</p>
      <p>插件技能和角色用 <code>插件名:名称</code> 定位。普通角色未匹配时，还可从 Harness local/global subagent 条目解析。/reload 后查看发现结果，prompt --json 核对索引。</p>
      <Sources paths={["python/ptc_worker/sdk/skills.py", "python/ptc_worker/skill_modules.py", "zig/engine/extensibility/harness/skill_notices.zig", "zig/engine/extensibility/harness/agents.zig", "zig/engine/agent/rlm/scheduler.zig", "docs/harness-notices.md", "python/tests/test_skill_modules.py", "tests/hooks-plugins.test.ts"]} />
    </> },
    { title: "Hooks 的配置、事件和返回协议", body: <>
      <p>用户 Hooks 写在 config.json 的 hooks 键或 hooks.json，项目写在 .pylon/settings.json 的 hooks 键。依次加载用户 config、用户 hooks 文件、兼容 ~/.claude/settings.json、用户插件、项目 Pylon settings、项目 Claude settings/settings.local、项目插件。</p>
      <Example>{`{
  "hooks": {
    "PreToolUse": [
      {
        "matcher": "Edit|Write",
        "hooks": [
          { "type": "command", "command": "python3 scripts/check-edit.py", "timeout": 30 }
        ]
      }
    ],
    "PreCompact": [
      { "command": "printf '%s' '压缩时保留验收标准和未完成验证'" }
    ]
  }
}`}</Example>
      <Fields rows={[
        ["matcher", "匹配原生工具名或别名，如 sh.run/Bash、edit.replace/Edit、fs.write/Write、mcp.call/MCP", "空值与 * 匹配全部，支持 |、首尾锚点和有限通配模式"],
        ["type / command", "当前支持 command，经 /bin/sh -c 执行，cwd 为工作区", "每次事件发现匹配项后顺序执行，插件命令展开安装根变量"],
        ["timeout", "每个 hook 的秒数，默认 60", "限制在 1–600 秒，记录超时、退出码、输出和时长"],
        ["PYLON_DISABLE_HOOKS=1", "daemon 环境中的关闭开关", "启动或重启 daemon 后使用该环境，跳过所有 hook"],
      ]} />
      <div className="table-scroll"><table><thead><tr><th>事件</th><th>时机与影响</th></tr></thead><tbody>
        <tr><td>SessionStart</td><td>根会话开始或恢复，每进程一次，不能阻塞</td></tr>
        <tr><td>UserPromptSubmit</td><td>用户输入记录和发送前，可阻止本次提交</td></tr>
        <tr><td>PreToolUse / PostToolUse</td><td>Python 单元及宿主 SDK 工具前后。Pre 可阻止或改写 updatedInput，Post 可反馈上下文</td></tr>
        <tr><td>Stop / SubagentStop</td><td>根轮次或子代理完成时，可要求继续，连续阻塞分别最多 5 / 3 次</td></tr>
        <tr><td>Notification</td><td>审批或空闲通知，不能阻塞</td></tr>
        <tr><td>PreCompact</td><td>摘要前，additionalContext 进入摘要指令</td></tr>
      </tbody></table></div>
      <p>stdin JSON 包含 hook_event_name、session_id、cwd 和对应 prompt/tool_input/tool_response 等字段，总量上限 48 KiB。环境包含 PYLON_WORKSPACE、CLAUDE_PROJECT_DIR、PYLON_SESSION_ID、PYLON_HOOK_EVENT，插件再增加根目录变量。退出 0 的普通文本加入上下文，JSON 可返回 additionalContext、systemMessage、continue/stopReason、decision/reason、permissionDecision 和 hookSpecificOutput。PreToolUse 的 updatedInput 替换参数后仍进入实际工具流程。退出 2 对可阻塞事件表示拒绝，对 PostToolUse 表示反馈。</p>
      <Example>{`pylon-agent hooks list --json
pylon-agent hooks test PreToolUse --tool edit.replace --input '{"path":"README.md"}'
/hooks
/reload`}</Example>
      <p>hooks test 会真正运行匹配命令。Hooks 由宿主进程执行，代码当前没有为这些命令套 Python 内核沙箱。项目和插件提供的 Hooks 同样遵循这个执行边界。</p>
      <Sources paths={["zig/engine/extensibility/hooks/hooks.zig", "zig/engine/extensibility/hooks/tool_use.zig", "zig/clients/cli/manage_hooks.zig", "docs/hooks-and-plugins.md", "tests/hooks-plugins.test.ts"]} />
    </> },
    { title: "能力包、资源开关与扩展边界", body: <>
      <Example>{`pylon-agent package install ./toolkit --local
pylon-agent package install npm:@team/notes@1.2.0
pylon-agent package install git:github.com/team/recipes@release
pylon-agent package list --json
pylon-agent package update --local
pylon-agent package remove ./toolkit --local
pylon-agent config list --json
pylon-agent config disable project/prompts/notes.md`}</Example>
      <p>本地包提供 skills/、prompts/、themes/，也可安装单个技能目录或 Markdown 模板。用户安装写 PYLON_HOME，--local 写当前 .pylon。列出和更新默认包含两个范围，--local 限定项目。package.json 若有 pi 对象，只收集声明资源。</p>
      <Example>{`{
  "pi": {
    "skills": ["tools/skills"],
    "prompts": ["templates/**/*.md", "!draft.md"],
    "themes": ["palette/river.json"]
  }
}`}</Example>
      <p>字段指定路径或 glob，支持 *、?、** 和排除、覆盖项。安装保存在对应 packages/&lt;来源哈希&gt; 快照中，receipt 记录来源、资源与哈希，公开入口通过链接引用快照，项目链接可随工作区移动。修改源目录后执行 update 才更新快照。项目公开资源被手动改过时更新报告冲突，移除保留已修改内容。</p>
      <p>npm 使用本机 registry，在临时前缀安装并关闭生命周期脚本。Git 支持 HTTPS、SSH、file URL 和 @ref，直接 Git 来源不接受符号链接。固定版本或 ref 显示 pinned，普通 update 跳过，切换版本时先移除再安装。失败返回下载、资源或写入错误。</p>
      <p>config enable/disable/toggle 使用列表中的完整 ID，写用户或项目 resources.json，不改快照。/config resources 中 Enter 切换，r 刷新，外部修改后 /reload。现有扩展入口包括声明资源、插件组件、Hooks、MCP 和个人 Python 技能，安装 npm 包本身不会启用任意 TypeScript 扩展代码。插件清单的 LSP 字段可校验和计数，当前实现没有相应的语言服务器启动流程。</p>
      <Sources paths={["zig/engine/extensibility/management/manage_package.zig", "zig/engine/extensibility/management/package_source.zig", "zig/engine/extensibility/management/package_resources.zig", "zig/core/resource_settings.zig", "zig/engine/extensibility/plugins/store.zig", "docs/packages.md", "tests/package_sources.test.ts", "tests/package_resources.test.ts"]} />
    </> },
    { title: "插件、Git/npm 来源和 Marketplace", body: <>
      <p>插件根需有 .pylon-plugin/plugin.json 或 .claude-plugin/plugin.json。下面可保存到 team-tools 的清单路径，只需保留使用的组件。</p>
      <Example>{`{
  "name": "team-tools", "version": "1.0.0",
  "description": "团队检查命令与角色",
  "skills": "skills", "commands": "commands", "prompts": "prompts",
  "agents": "agents", "hooks": "hooks/hooks.json", "mcpServers": ".mcp.json"
}`}</Example>
      <p>name 决定安装标识和命名空间，version 用于展示，description 用于搜索，后续字段指定插件内相对目录或文件，这些值也是当前默认路径。hooks 和 mcpServers 可使用内联对象。技能、命令、角色、hook 与 MCP 配置中的 <code>{'${PYLON_PLUGIN_ROOT}'}</code>、<code>{'${CLAUDE_PLUGIN_ROOT}'}</code> 展开为安装根目录。通过 <code>/team-tools:review</code> 或 skills.invoke("team-tools:review") 调用相应资源。</p>
      <Example>{`pylon-agent plugin validate ./team-tools
pylon-agent plugin install ./team-tools --local
pylon-agent plugin install https://example.org/team/tools.git
pylon-agent plugin install npm:@team/tools@1.2.0
pylon-agent plugin list --json
pylon-agent plugin disable team-tools --local
pylon-agent plugin enable team-tools --local
pylon-agent plugin update team-tools --local
pylon-agent plugin remove team-tools --local`}</Example>
      <p>默认操作用户范围，--local 选择项目。安装副本与 registry.json 位于各范围 plugins/ 下，删除保留原始来源。更新采用登记的本地、Git、npm 或市场来源并保留启用状态，固定版本和 ref 跳过更新。--force 可在 CLI 明确覆盖，TUI 不自动添加。</p>
      <p>本地市场在 market/.claude-plugin/marketplace.json 写入下列结构，把插件放进 market/plugins/team-tools。owner.name 必填，plugins[].name 要与插件清单一致，source 相对市场根解析。远端条目也可声明 Git 仓库、ref 和子目录。</p>
      <Example>{`{
  "name": "local-tools",
  "owner": { "name": "Team" },
  "plugins": [
    { "name": "team-tools", "source": "./plugins/team-tools", "description": "团队检查" }
  ]
}`}</Example>
      <Example>{`pylon-agent plugin marketplace add ./market
pylon-agent plugin marketplace add owner/repository
pylon-agent plugin marketplace list --json
pylon-agent plugin marketplace update local-tools
pylon-agent plugin search 检查 --json
pylon-agent plugin install team-tools@local-tools --local
pylon-agent plugin marketplace remove local-tools`}</Example>
      <p>市场登记只属于用户，保存到 $PYLON_HOME/plugins/marketplaces.json。登记或更新后再显式安装插件，市场更新不会升级已安装插件。Git 更新采用快进，注销市场清理管理的检出副本，保留本地源目录和已安装插件。</p>
      <Sources paths={["zig/engine/extensibility/plugins/store.zig", "zig/engine/extensibility/management/manage_plugin.zig", "zig/engine/extensibility/plugins/catalog.zig", "docs/hooks-and-plugins.md", "tests/hooks-plugins.test.ts", "tests/package_sources.test.ts"]} />
    </> },
    { title: "在 TUI 中安装、更新和管理插件", body: <>
      <Example>{`/plugins 检查
/plugin
/plugins list
/plugins disable team-tools project
/plugins enable team-tools project
/reload`}</Example>
      <p>/plugins 与 /plugin 打开合并目录，搜索读取本地登记市场、已安装插件和 MCP 元数据。多个词共同过滤，名称和别名优先匹配。方向键选择，Page Up/Down 每次八行，Tab / Shift+Tab 切换全部、已安装、可安装和 MCP，Esc 返回。</p>
      <Fields rows={[
        ["市场条目 Enter", "审查来源、版本和安装范围，Tab 切换用户或项目", "y 安装并启用，n / Esc 取消，远端来源此时可能联网"],
        ["已安装 Enter / Ctrl+U / Delete", "切换启用、审查更新、移除所选范围副本", "每次变更展示确认，完成后保留搜索并刷新实际状态"],
        ["Ctrl+A", "独立字段输入目录、Git URL 或 npm:spec", "Enter 审查来源，Tab 选范围，y 安装，搜索文本只用于筛选"],
        ["Ctrl+G", "打开用户市场登记面板，空市场也可管理", "Ctrl+A 登记，Ctrl+U 更新，Delete 注销，Enter 搜索所选市场"],
        ["Ctrl+R", "重读本地登记和目录", "不会下载或升级包，外部变更后可再 /reload"],
        ["MCP Enter / Ctrl+O", "切换启用，或进入 /mcp 连接管理", "服务建议只展示步骤，端点和凭据需用户注册"],
      ]} />
      <p>面板后台调用原生 CLI。本地路径操作带 expect-local，远端来源及市场变更带 expect-source 摘要，执行前核对 URL、ref、子目录和登记。来源改变时刷新重新审查，来源内部未固定内容仍可能变化。确认后关闭面板不会终止已启动安装，完成与重载失败以回执和刷新列表为准。</p>
      <Sources paths={["zig/clients/tui/state/plugin_actions.zig", "zig/clients/tui/state/plugin_search.zig", "zig/engine/extensibility/plugins/review.zig", "zig/engine/extensibility/management/manage_plugin.zig", "tests/plugin_panel.test.ts", "tests/plugin_panel_remote.test.ts"]} />
    </> },
    { title: "MCP 注册、cwd、环境变量与项目授权", body: <>
      <Example>{`pylon-agent mcp add reports --cwd "tools/report server" --env API_TOKEN=REPORTS_TOKEN -- python3 server.py --verbose
pylon-agent mcp add issues --url https://issues.example.org/mcp --bearer-token-env-var ISSUES_TOKEN
pylon-agent mcp list
pylon-agent mcp get reports
pylon-agent mcp remove reports

# TUI
/reload
/mcp`}</Example>
      <p>注册写用户 config.json 的 mcpServers，只更新对应名称并保留其他配置，不启动服务。-- 后的参数全部交给服务，包括后续同名选项。--env CHILD=SOURCE 保存引用，连接时从 daemon 环境取 SOURCE。全局 --cwd 选择工作区，mcp add 后的 --cwd 只改变服务目录。</p>
      <Example>{`{
  "mcpServers": {
    "reports": {
      "type": "stdio", "command": "python3",
      "args": ["server.py", "--verbose"],
      "cwd": "tools/report server",
      "env": { "API_TOKEN": "\${REPORTS_TOKEN}" },
      "enabled": true, "timeout_ms": 120000,
      "disabled_tools": ["delete_report"]
    }
  }
}`}</Example>
      <p>变量引用也支持 <code>{'${VAR:-default}'}</code>，缺少无默认值变量会诊断。相对 cwd 在每个活动工作区解析，省略则使用工作区，目录不存在会连接失败。跨项目共享安装可用绝对路径。get 遮盖字面 env 与 header 值。</p>
      <Fields rows={[
        ["type / command / args / cwd / env", "stdio 子进程及独立目录，命令与参数以数组保存", "环境来自 daemon 启动时快照，调整外部变量后重启"],
        ["type=http / url / headers / oauth", "HTTP 地址、请求头和是否强制 OAuth", "oauth 默认 false，--oauth 与显式 Authorization 或 bearer-token-env-var 冲突"],
        ["enabled / timeout_ms", "默认 true / 120000，控制启用和请求超时", "timeout_ms 限制在 1000–1800000 毫秒，重载后采用新定义"],
        ["enabled_tools / disabled_tools", "按完整工具名限制发现与调用，也接受 enabledTools / disabledTools", "允许列表缺省不额外限制，空数组不开放工具，禁用项优先"],
        ["always_allow", "可跳过普通工具审批的名称数组，默认空", "仍需项目来源信任，plan 继续拒绝非只读 MCP"],
      ]} />
      <p>项目定义放 .mcp.json，项目插件也可提供 MCP。它们运行在内核沙箱之外，首次使用需在 /mcp 审查并允许。信任记录按工作区和服务名写用户 config.json 的 mcp_trust，stdio 核对原始 command、args、cwd，HTTP 核对原始 URL。更改目录、命令或地址需重新信任。项目授权不能借用用户账号凭据。</p>
      <p>/mcp 中 e 启停，r 重连，t 看工具，项目条目 a / x 允许或拒绝。CLI 修改后 /reload 或重启 daemon。connecting 表示连接进行中，ready 才表示握手和目录完成，failed 可检查目录、环境、认证或协议错误。</p>
      <Sources paths={["zig/engine/extensibility/management/manage_mcp.zig", "zig/engine/mcp/config.zig", "zig/engine/mcp/server_entry.zig", "zig/engine/mcp/stdio.zig", "zig/engine/mcp/registry.zig", "docs/mcp-registration.md", "tests/mcp_registration.test.ts", "tests/mcp_lifecycle.test.ts"]} />
    </> },
    { title: "MCP OAuth、静态 Token 与重连", body: <>
      <Example>{`pylon-agent mcp add issues --url https://issues.example.org/mcp --oauth
pylon-agent mcp login issues --no-browser
pylon-agent mcp logout issues`}</Example>
      <p>替换为真实服务地址。OAuth 经 Python 3 helper 发现授权信息、PKCE 和回环回调完成，CLI 可加 --client-id、--port、--scopes。oauth=true 时缺少服务名及完整 URL 匹配的有效授权就停止请求。HTTP 401 可刷新并单次重试，凭据在用户 mcp-oauth/。替换或删除定义会清理缓存，--force 替换后重新登录。</p>
      <p>TUI 选中启用且可信的用户 HTTP 服务，按 l 审查名称和端点，再按 y 启动本地 mcp login NAME --no-browser。c 复制授权 URL，用户在浏览器打开，Esc / Ctrl+C 停止本地流程。Authorized 表示 CLI 已保存授权，随后重连，等 ready 才确认握手。自定义 client、端口或 scopes 走 CLI 参数。</p>
      <p>已有静态 token 时按 p，等输入提示后粘贴 token 本体，不带 Bearer 前缀。固定遮罩支持 Backspace、Ctrl+U 清空、Enter 保存验证、Esc 取消。凭据经本地 socket 传送，写同一个用户授权存储，替换旧静态 token 或 OAuth grant。失败时可能显示 Token saved · verification pending，r 重试，p 更换。</p>
      <p>静态输入和交互 OAuth 只接受启用、可信、固定 HTTPS 或回环 HTTP 用户注册，并拒绝已有 Authorization header。项目、stdio、ACP 条目不在这里管理用户凭据。TUI 前后核对完整 URL，daemon 绑定包含 query 的实际 URL，面板隐藏 query 与 fragment。</p>
      <p>d 或 Delete 再按 y 删除本地凭据，保留定义，也不撤销远端 token，禁用的可信用户 HTTP 服务仍可删除凭据。取消、断连或切会话清理未提交字段。重连遇到正在刷新 token 的连接会共用刷新结果，保存旋转后的 token，也可替换卡住的普通握手。认证失败、网络不可达、验证超时与握手拒绝保留实际状态。</p>
      <Sources paths={["zig/clients/tui/state/mcp_login.zig", "zig/clients/tui/state/mcp_connections.zig", "zig/engine/mcp/connections.zig", "zig/engine/mcp/oauth.zig", "zig/core/oauth_helper.zig", "docs/mcp-registration.md", "tests/mcp_oauth.test.ts", "tests/mcp_oauth_retry.test.ts", "tests/mcp_tui_credentials.test.ts"]} />
    </> },
    { title: "发现 MCP 服务和工具，再执行调用", body: <>
      <p>/mcp 的 c 或 / 打开服务目录，按名称、别名、发布者、分类和说明过滤。已登记服务进入实时列表，requires setup 展示注册步骤。目录先取可信注册，再取内置 Linear、Notion、Slack 元数据，最后取用户 mcp-services.json，同 ID 先到者胜出。目录不提供凭据或自动注册。</p>
      <Example>{`{
  "version": 1,
  "entries": [
    {
      "server": "reports", "label": "Reports",
      "category": "Analytics", "description": "查询仪表盘摘要",
      "aliases": ["metrics"], "publisher": "Data team"
    }
  ]
}`}</Example>
      <p>文件位于 $PYLON_HOME/mcp-services.json。server 使用 1–32 位小写字母、数字、下划线或连字符，其他字段用于展示和检索。最多 50 项、256 KiB，重新打开目录读取修改。URL、凭据或 connected 字段不会建立连接，文件错误也不会破坏已注册服务。</p>
      <Example>{`connections = await mcp.list_connections()
scope = await mcp.search_tools("issue", limit=20)
print(scope["tools"], scope["unavailable"], scope["truncated"])

# work 实际提供 find_issues，且 schema 接受 query 时
info = await mcp.describe_tool("work", "find_issues")
print(info["inputSchema"])
result = await mcp.call_tool("work", "find_issues", {"query": "open"})
print(result)`}</Example>
      <p>list_connections 省略禁用和未信任服务，connected 要求完整目录。search_tools 不指定连接时最多搜索八个已连接服务，默认 20 个匹配，limit 为 1–50，失败服务进 unavailable，truncated 表示仍有结果。指定连接时直接抛错。list_tools 和 describe_tool 返回实时 schema。</p>
      <p>服务元数据还有 <code>await mcp.list_plugins(connection_status="not_connected", limit=10)</code> 与 search_plugins，分页用 nextCursor。工具目录最多跟随 25 页 cursor，失败刷新保留上份完整目录。call_tool 与 mcp.call 进入同一宿主调用，经过 Hooks、可见性、权限、取消和结果映射。结构化结果优先，服务工具失败抛 McpToolError。旧同步 servers/tools/search/describe 继续可用。</p>
      <Sources paths={["python/ptc_worker/sdk/mcp.py", "python/ptc_worker/sdk/mcp_discovery.py", "zig/engine/mcp/discovery.zig", "zig/engine/mcp/catalog.zig", "zig/engine/mcp/client.zig", "docs/mcp-discovery.md", "tests/mcp_discovery.test.ts", "python/tests/test_mcp_discovery.py"]} />
    </> },
    { title: "Git diff、Review 和独立 Worktree", body: <>
      <Example>{`pylon-agent diff --json
pylon-agent review --uncommitted 检查导出兼容性
pylon-agent review --base main 检查调用方
pylon-agent review --commit HEAD --json
pylon-agent --worktree ui-audit

# TUI
/diff
/review --base main 检查状态同步`}</Example>
      <p>uncommitted 为默认范围，包含暂存、未暂存和未忽略的新文件。新文件经 git diff --no-index 与 /dev/null 比较，最多展开 50 个，总补丁限制 2 MiB，省略项显示提示。base 解析分支后使用与 HEAD 的三点 diff，证据检索固定在解析后的 HEAD。commit 查看指定提交，合并提交按第一父提交处理。</p>
      <p>/review 发送 review.run，由 daemon 收集补丁，最多执行 12 个审查步骤。模型可用 review_search 进行固定字符串 Git 检索并带三行上下文，最终输出 summary 和 P0–P3 分类的 path、line、message，最后一步关闭工具。未提交证据读取实时工作树，分支和提交范围读取固定 revision。结果写 review.result，不改文件，不执行普通 Python 工具。</p>
      <p>--worktree NAME 根据 Git 公共目录真实路径计算仓库标识，在 <code>$PYLON_HOME/worktrees/&lt;仓库哈希&gt;/NAME</code> 创建或重开工作树。新建从 HEAD 建立 pylon/NAME 分支，名称需字母或数字开头，其余只接受字母、数字、-、_。创建后切换工作区，未提交文件不自动复制，也不自动合并或删除工作树。</p>
      <Sources paths={["zig/core/git.zig", "zig/core/protocol/review.zig", "zig/engine/agent/review.zig", "zig/clients/tui/client_host.zig", "zig/core/worktree.zig", "tests/workspace-tools.test.ts", "tests/native-launcher.test.ts"]} />
    </> },
    { title: "Harness 条目、Refine 审查与回滚", body: <>
      <Example>{`/refine 只提取已验证的测试约定
/refine --global 检查可跨项目复用的偏好
/refine history
/refine rollback refine_ID
/system-prompt`}</Example>
      <p>refine_ID 替换为实际修订 ID。模型读取近期会话和条目，为每项提出独立建议。方向键选项，Page Up/Down 看差异，Enter 或 y 批准，n 拒绝，Esc 关闭，新一轮审查替换旧待审列表。批准前核对目标、原因和期望效果，未批准不写入。</p>
      <Fields rows={[
        ["memory / prompt / skill / subagent", "事实、补充指令、Python 调用引用、委派角色", "prompt 追加上下文，skill 保存模块和调用说明，写条目不安装模块"],
        ["local", "会话工件的 harness/，通常为 session-artifacts/<session_id>/harness/", "仅当前会话，重启后可读，其他会话和子会话各自独立"],
        ["global", "用户 $PYLON_HOME/harness/", "跨工作区共享，需显式 --global 或 SDK global_ 选择"],
        ["harness_state.json / refinement_history.jsonl", "schema 1 状态与逐条修订历史", "记录 before/after、version、理由和回滚来源，审批采用宿主保存提案"],
        ["harnessRefinements", "用户 config.json 布尔值优先，再取 settings.json，缺省 true", "false 关闭条目读写、摘要与审查，保留数据，项目不能开启"],
      ]} />
      <Example>{`local = rlm.get_harness_state()
shared = get_harness_state(global_=True)
print(local.overview())
print(shared.search("测试约定", kind="memory", limit=3))
print(harness.get("subagent", "local:reader"))

# 直接写入仍经过宿主写权限
entry = harness.create_memory(
    "测试约定", "使用本地 registry fixture", id="test-registry"
)
print(entry.id, local.file_path)`}</Example>
      <p>读取时获取宿主当前状态，默认查本会话，global_ 或 global:ID 选共享条目。宿主决定目录，改 Python 环境变量不会改目标。plan 拒绝写入，其他模式使用写权限流程。普通请求把每类最多三项、每项最多 140 字符及近期十条改进记录放入动态摘要，按目标与近期对话排序，全文用 get/search 查询。</p>
      <p>结构化 rollback 先生成逆向提案，批准后记录新修订。当前内容或版本已变时报告冲突，已回滚项返回 AlreadyRestored。旧文件提案继续保留，历史标记 file，使用 16 位十六进制 ID，回滚核对文件仍等于 after，才恢复 before 或删除当时新建文件。两类历史使用同一查看入口。</p>
      <Sources paths={["zig/engine/extensibility/harness/continual.zig", "zig/engine/extensibility/harness/review.zig", "zig/engine/extensibility/harness/revisions.zig", "zig/engine/extensibility/harness/digest.zig", "zig/engine/kernel/harness_state.zig", "python/ptc_worker/sdk/continual_harness.py", "docs/refine.md", "tests/refine.test.ts", "tests/harness_state.test.ts"]} />
    </> },
    { title: "自动 Refine 与跨会话记忆", body: <>
      <p>自动改进默认关闭，<code>/refine auto on</code> 启用额外模型调用，也可编辑用户 settings.json。下列为源码默认值，enabled 改 true 表示授权对应后台请求。</p>
      <Example>{`{
  "autoRefine": {
    "enabled": false, "compact": true,
    "cooldownMs": 1200000, "turnInterval": 25
  }
}`}</Example>
      <p>enabled 和 compact 都为 true 时，成功压缩登记 pending，在空闲边界检查。cooldownMs 默认 20 分钟，0 取消冷却，每次已开始尝试都计入，包括失败和空结果。turnInterval 最小 1，当前保留作兼容字段，达到轮数不会单独触发。等待与冷却只在 daemon 内存。</p>
      <p>仅持久、允许写入、连接费用提示与审查客户端的根会话参与。plan、离线、临时、归档、Factory、子会话和无交互客户端跳过，待审提案、排队输入及前台工作优先。一次无工具调用使用当前模型，计入用量并关闭自动重试，每次前提示费用。full_access 可自动保存本会话有效条目，ask、auto_edit、auto 逐项确认，部分写入失败报告已保存数量。</p>
      <Example>{`/refine auto status
/refine auto on
/refine auto off
/refine history

pylon-agent memory status
pylon-agent memory enable project
pylon-agent memory add project "Parser fixtures 位于 testdata"
pylon-agent memory search parser
pylon-agent memory enable project --auto
pylon-agent memory disable project`}</Example>
      <p>auto off 关闭用户开关并取消本 daemon 后台任务，移除未批准自动提案，已发送请求仍可能计费，已保存项可回滚。跨会话 memory 索引使用独立机制，project 和 personal 默认关闭，project 按真实工作区隔离，personal 在用户目录共享。启用后本地关键词召回最多三条相关记录，--auto 从完成轮次本地提取，不额外调用模型。记录时间和 revision，过期提示需核验。</p>
      <p>memory disable 暂停召回但保留条目，<code>memory forget project ID</code> 按列表 ID 删除。跨会话索引、memory.md 和 Harness 结构化 memory 分别存储与管理。</p>
      <Sources paths={["zig/engine/session/auto_refine.zig", "zig/engine/agent/auto_refine.zig", "zig/engine/extensibility/harness/memory.zig", "zig/engine/extensibility/harness/memory_extract.zig", "docs/refine.md", "docs/harness-workflows.md", "tests/auto_refine.test.ts"]} />
    </> },
    { title: "本地 Trace、问题扫描和技能草案", body: <>
      <Example>{`pylon-agent trace --no-open
pylon-agent trace scan --json
pylon-agent trace improve --json
pylon-agent trace improve --install REVIEW_ID
/traces preview`}</Example>
      <p>trace 打开本地历史浏览器，--no-open 只启动本地查看服务。scan 找可能问题，improve 读取当前工作区会话的当前分支，分析重复读取、大输出、失败检查、委派和压缩前后验证，不请求模型。sessionRef 可在浏览器定位，步骤链接跳到 journal 证据，读取失败按会话报告。</p>
      <p>草案需要至少两次有匹配文件类别、操作和通过检查的完成轮，相同 fork 证据去重。手动执行、未完成调用、隐藏失败或缺少收尾检查不会计入成功流程。REVIEW_ID 替换为已看过全文的 reviewId，安装前重新计算草案并核对摘要，只在项目 .pylon/skills/ 创建新 SKILL.md，拒绝覆盖和符号链接父目录。</p>
      <p>/traces preview 使用本地 session.trace，p 看步骤，v 看当前分支拟上传 JSON，r 刷新。本地 trace 可以包含完整会话和工具内容，检查成功也需结合实际覆盖判断。</p>
      <Sources paths={["zig/clients/trace/trace.zig", "zig/clients/trace/trace_improvements.zig", "zig/clients/trace/trace_skills.zig", "zig/clients/tui/state/traces.zig", "docs/trace-improvements.md", "tests/trace_improvements.test.ts", "tests/trace_daemon.test.ts"]} />
    </> },
    { title: "Telemetry 与 Trace 上传的配置、登录和回执", body: <>
      <p>两通道默认关闭且没有内置收集地址。先在用户 config.json 合并完整 POST 地址，下例假设本机已有 collector。地址要求 HTTPS 或回环 HTTP，拒绝 URL 凭据、query、fragment 和重定向。</p>
      <Example>{`{
  "telemetry": { "endpoint": "http://127.0.0.1:8787/usage" },
  "traces": { "endpoint": "http://127.0.0.1:8787/traces" }
}`}</Example>
      <Example>{`pylon-agent telemetry status
pylon-agent telemetry on
pylon-agent traces status
# 当前进程环境先提供专用 PYLON_TRACES_TOKEN
pylon-agent traces login
pylon-agent traces on

# TUI 中先查看待上传内容
/traces preview
/traces upload
/traces upload-all
/traces off
/telemetry off`}</Example>
      <Fields rows={[
        ["telemetry.endpoint / traces.endpoint", "完整收集地址，写用户 config.json", "PYLON_TELEMETRY_URL / PYLON_TRACES_URL 覆盖进程地址，daemon 环境需重启更新"],
        ["telemetry on / traces on", "分别对当前通道的精确 URL 授权", "endpoint 或 enabled=true 不产生授权，换地址重新开启"],
        ["traces login / PYLON_TRACES_TOKEN", "保存进程专用 token，绑定配置 URL", "只写本地，不验证服务或开启上传，telemetry 不使用凭据"],
        ["enabled=false", "用户 config.json 或项目 .pylon/settings.json 的通道禁用项", "项目只能关闭，不能设置目标或授予上传授权"],
        ["DO_NOT_TRACK / PI_OFFLINE / PYLON_OFFLINE", "设 1 阻止两个通道", "PYLON_TELEMETRY=0 或 PYLON_TRACES=0 分别阻止"],
      ]} />
      <p>telemetry 每个已授权模型循环发送 schema、kind、outcome、child、duration_ms、model_steps、requests 和 token/cache 计数。自动 trace 覆盖持久根会话新完成轮，手动 upload 读取当前根分支，upload-all 读取工作区未归档根会话当前分支，报告成功、失败和空结果数。trace JSON 包含 schema、kind、scope 和有序 steps，只投影固定步骤类别、计数、时长、工具成功标记与完成状态。</p>
      <p>上报正文省略提示词、回答、代码、参数、工具输出、错误文本、模型名、路径、会话 ID、价格和凭据。collector 仍可看到网络地址与时序，带 token 的 trace 可关联账号。本地预览、完整导出和 Gist 分享各有内容范围，应检查实际产物。</p>
      <p>上传经 curl，五秒超时，关闭 curlrc、代理和重定向，仅 HTTP 2xx 记为接收成功，不保存响应正文，不自动重试或补传。用户目录的 telemetry.consent.json、traces.consent.json、对应 last.json 和 traces.credential.json 使用 0600 权限。off 删除授权，待发送任务再次检查，已发请求可能完成。关闭不删除历史回执或已存 token，远端撤销与保留由 collector 管理。</p>
      <Sources paths={["zig/core/reporting/settings.zig", "zig/core/reporting/trace.zig", "zig/core/reporting/transport.zig", "zig/engine/agent/reporting.zig", "zig/daemon/dispatch_reporting.zig", "zig/clients/cli/telemetry.zig", "docs/telemetry.md", "tests/telemetry.test.ts"]} />
    </> },
  ],
  files: [
    "zig/engine/policy/policy.zig", "zig/engine/policy/sandbox/sandbox.zig", "zig/engine/session/approval_gate.zig",
    "zig/engine/extensibility/harness/context.zig", "zig/engine/extensibility/harness/skills.zig",
    "zig/engine/extensibility/harness/agents.zig", "zig/engine/extensibility/hooks/hooks.zig",
    "zig/engine/extensibility/management/manage_package.zig", "zig/engine/extensibility/management/manage_plugin.zig",
    "zig/engine/extensibility/management/manage_mcp.zig", "zig/engine/mcp/registry.zig",
    "zig/engine/mcp/connections.zig", "python/ptc_worker/sdk/mcp_discovery.py",
    "zig/engine/agent/review.zig", "zig/engine/extensibility/harness/continual.zig",
    "zig/core/worktree.zig", "zig/core/reporting/settings.zig", "zig/clients/trace/trace_improvements.zig",
    "docs/workspace-customization.md", "docs/hooks-and-plugins.md", "docs/mcp-registration.md", "docs/refine.md", "docs/telemetry.md",
    "tests/hooks-plugins.test.ts", "tests/plugin_panel_remote.test.ts", "tests/mcp_registration.test.ts",
    "tests/mcp_tui_credentials.test.ts", "tests/refine.test.ts", "tests/telemetry.test.ts",
  ],
}
