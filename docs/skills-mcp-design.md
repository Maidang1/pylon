# pylon Skills 与 MCP 支持设计

> **状态**：设计稿，尚未实现。
>
> Skills 的目录、`SKILL.md` 格式与调用语义参考 Claude Code，尽量做到 `.claude/skills/` 下的现成 Skill 不改就能用；MCP 按 Model Context Protocol 规范实现客户端，配置文件与 Claude Code 的 `.mcp.json` 兼容。两者都按 PTC-First 改造：模型仍然只有 `python_repl` 一个工具，Skill 和 MCP 工具都通过预导入的 Host SDK 使用。
>
> 仍在原型阶段：现有 `.pylon/skills` 的格式与 `harness.load_skill` 直接被替换，不做兼容层与数据迁移。

---

## 1. 背景与目标

### 1.1 现状

`harness/harness.zig` 已有一个最小的 Skills 实现：

* 只扫描 `<workspace>/.pylon/skills/<name>/SKILL.md`；
* 描述取文件第一个非空行（去掉 `#`），没有 frontmatter；
* 每次模型调用都把全部 Skill 的 `name: description` 写进 system prompt；
* 模型用 `harness.load_skill(name)` 读正文，正文作为 cell 的返回值出现在 `function_call_output` 里（受 24KB 截断，压缩后丢失）；
* 用户不能直接调用 Skill，也不能控制模型看到哪些 Skill；
* `/refine` 会生成 Skill 提案并写入上述目录。

MCP 完全没有。

### 1.2 目标

| 场景 | 用户期望 |
|---|---|
| **复用 Skill** | 把 Claude Code 的 Skill 目录（`~/.claude/skills`、`.claude/skills`）原样拿来用 |
| **控制模型可见性** | 每个 Skill 可以设为"模型可自动调用"、"只有我能 `/name` 调用"、"只给模型用"、"关闭"；可以按用户、项目、会话设置 |
| **用户调用 Skill** | 在 TUI 输入 `/skill-name 参数` 直接按该 Skill 执行任务 |
| **接入 MCP 服务器** | 配好 `.mcp.json` 后，模型能在 Python 里调用 MCP 工具，结果留在内核变量里按需加工 |
| **权限一致** | MCP 调用和 SDK 写文件、越沙箱命令一样走同一个权限门，五种模式语义不变 |
| **失败如实告知** | 服务器起不来、断线、超时、Skill 格式错误，都在 TUI 和 system prompt 中如实呈现 |

### 1.3 明确不做

* 插件 / 市场、企业托管配置（managed settings）。
* Skill frontmatter 中的 `allowed-tools`、`hooks`、`model`：pylon 只有 `python_repl` 一个工具，权限边界由沙箱与权限门决定，不按 Skill 放宽（字段可以写，解析时忽略，`/skills` 面板标注"已忽略"）。
* 子目录嵌套发现（monorepo 中 `packages/x/.claude/skills`）。
* `sampling`、`elicitation`（客户端不声明这些 capability）。用户配置的 HTTP MCP 服务已支持浏览器 OAuth 和静态 header 鉴权，详见 README 的 Local workflows。
* 旧版 HTTP+SSE 传输（2024-11-05 规范）；只做 stdio 与 Streamable HTTP。
* 文件监听：Skill 目录在每次构建 instructions 时重新扫描（现在就是这样，成本可以忽略）。

---

## 2. 总体结构

```text
                     ┌──────────────── pylond (Zig) ─────────────────┐
TUI ──NDJSON──▶ server.zig ──▶ agent/loop.zig ──instructions──▶ LLM
 /skills /mcp            │            ▲ 注入 Skill 正文
 /<skill> args           │            │
                         ▼            │
                  harness/skills.zig ◀┤  发现 / 解析 / 可见性 / 渲染
                  mcp/registry.zig  ◀─┤  每个 workspace 一组 MCP 连接
                         ▲            │
                         │ host_call  │
                  ptc/tools.zig ──────┘  统一权限门 policy.check
                         ▲
                  Python 内核：skills.*、mcp.*（预导入 SDK）
                                          mcp/stdio.zig ──▶ 子进程（沙箱外）
                                          mcp/http.zig  ──▶ 远程服务器
```

* **Skill 与 MCP 都是 workspace 级资源**，与现有 `HarnessManager`、`ShadowGit` 一样挂在 `runtime.Workspace` 上，同一工作区的会话（包括 RLM 子会话）共享。
* **可见性与权限状态按根会话生效**：子 Agent 继承根会话的 Skill 可见性与 MCP 授权，与现在共享 policy 的方式一致。
* **System prompt 只放索引**：Skill 只列名称与描述，MCP 只列服务器与工具名；完整正文和 JSON Schema 按需加载（渐进式披露）。

---

## 3. Skills

### 3.1 来源与优先级

| 来源 | 路径 | 说明 |
|---|---|---|
| 用户 | `~/.pylon/skills/<name>/SKILL.md` | 个人 Skill，所有工作区可见 |
| 项目 | `<workspace>/.pylon/skills/<name>/SKILL.md` | 随仓库提交；`/refine` 写入这里 |
| Claude Code 用户 | `~/.claude/skills/<name>/SKILL.md` | 兼容来源，`skills.claude_compat=false` 时不扫描 |
| Claude Code 项目 | `<workspace>/.claude/skills/<name>/SKILL.md` | 同上 |

同名时按 **用户 > 项目** 取（与 Claude Code 一致：个人配置覆盖仓库内容），同一层级里 `.pylon` 优先于 `.claude`。被覆盖的 Skill 在 `/skills` 面板中显示为"被 `<source>` 覆盖"，不参与索引。

只扫描一层目录，跳过符号链接指向工作区外的条目（与 `policy.resolvePath` 的处理一致），单个 `SKILL.md` 上限 256KB。

### 3.2 `SKILL.md` 格式

```markdown
---
name: release-notes
description: Draft release notes from merged PRs since the last tag. Use when the user asks for release notes or a changelog.
argument-hint: "[version]"
disable-model-invocation: false
user-invocable: true
context: inline
---

# Release notes

1. Find the last tag: `sh.run("git describe --tags --abbrev=0")`.
...
Target version: $ARGUMENTS
Templates live in ${PYLON_SKILL_DIR}/templates/.
```

| 字段 | 必填 | 含义 |
|---|---|---|
| `name` | 否 | Skill 标识与 slash 命令名；缺省取目录名。必须匹配 `[a-z0-9-]{1,64}`，否则该 Skill 无效 |
| `description` | 建议 | 做什么 + 何时使用，≤1024 字符；缺省取正文第一段（兼容旧格式） |
| `argument-hint` | 否 | 补全时显示的参数提示 |
| `disable-model-invocation` | 否 | `true`：模型看不到也调不了，只能用户 `/name` 调用 |
| `user-invocable` | 否 | `false`：不出现在 slash 菜单，只供模型使用 |
| `context` | 否 | `inline`（默认）把正文注入当前会话；`fork` 在 RLM 子 Agent 中执行（见 3.5.4，第三期） |
| `allowed-tools` / `hooks` / `model` / `agent` | — | 兼容 Claude Code，解析时忽略并在面板标注 |

**frontmatter 解析**：只支持 YAML 的一个子集——平铺的 `key: value`、带引号或不带引号的字符串、布尔值、`[a, b]` 形式的列表。遇到块标量（`|`、`>`）或嵌套结构时该 Skill 标记为无效，并在 `/skills` 中显示具体行号；不会静默截断描述。没有 frontmatter 的文件按旧格式处理。

### 3.3 可见性

这是本设计的核心。可见性拆成两个独立维度，对应 Claude Code 的两个 frontmatter 开关：

* **model**：模型能否在 system prompt 的 Skill 索引中看到它，并通过 `skills.invoke` 调用；
* **user**：用户能否在 slash 菜单中看到它，并通过 `/name` 调用。

对外用四个取值表达组合：

| 取值 | model | user | 等价的 frontmatter | 典型用途 |
|---|:-:|:-:|---|---|
| `auto` | ✓ | ✓ | 默认 | 通用工作流，模型按描述自行判断何时使用 |
| `manual` | ✗ | ✓ | `disable-model-invocation: true` | 有副作用、需要人决定时机的流程（发布、部署、提交） |
| `model` | ✓ | ✗ | `user-invocable: false` | 背景知识类 Skill，用户直接调用没有意义 |
| `off` | ✗ | ✗ | — | 临时禁用，或屏蔽某个不想要的兼容来源 Skill |

#### 3.3.1 设置层级

有效值由下列来源按优先级从低到高逐层覆盖，后者覆盖前者：

1. **frontmatter**：Skill 作者给的默认值；
2. **用户配置** `~/.pylon/config.json`；
3. **项目配置** `<workspace>/.pylon/settings.json`（可提交，团队共享）；
4. **会话设置**：在 TUI `/skills` 面板中切换，只对当前根会话生效。

配置文件格式（用户、项目相同）：

```json
{
  "skills": {
    "claude_compat": true,
    "visibility": {
      "*": "auto",
      "deploy": "manual",
      "legacy-*": "off"
    }
  }
}
```

* key 是 Skill 名，或带一个结尾 `*` 的前缀匹配；`"*"` 是本层的默认值。同一层内精确名优先于前缀，较长前缀优先于较短前缀。
* `"*": "manual"` 可以一键让模型看不到该层以下的所有 Skill，只保留用户手动调用。
* 未知取值让该层配置整体无效，并通过 `system.notice` 报告。

会话设置以 `session_info` entry（`skill_visibility: {name: value}`）写入会话文件：daemon 重启、重新 attach 后保留；它属于元数据，按文件顺序取最后的值，撤销不回退（与标题等元数据一致，见 `persistence-design.md` §3）。面板中切换时可以选择"保存到项目"或"保存到用户"，此时写入对应配置文件（原子写入，保留其它字段），不再写会话设置。

#### 3.3.2 生效与执行

* **下一步生效**：`buildInstructions` 每个模型 step 都会重建，切换可见性后，下一次模型请求的 Skill 索引就会变化，不需要重启内核或会话。
* **不只是隐藏**：`skills.invoke` 在 host 端重新计算可见性，对 `manual` / `off` 的 Skill 返回 `HostCallError("Skill 'deploy' is not available to the model (visibility: manual)")`。模型即使从对话历史中得知名字也调用不了。`skills.list()` 只返回 model 可见的 Skill。
* **已注入的正文不撤回**：把一个已经调用过的 Skill 切到 `manual`，之前注入到历史里的正文仍在上下文中，只是之后不能再调用，压缩后也不再重新注入（3.6）。切换时在 `/skills` 面板提示这一点。
* **子 Agent**：RLM 子会话使用根会话的有效可见性。
* `user` 维度只影响 slash 菜单与 `skill.invoke` 命令；被设为 `model` 的 Skill，用户用 `/name` 调用时提示"该 Skill 只供模型使用"。

### 3.4 渐进式披露与预算

三层加载，与 Claude Code 一致：

1. **索引**（每次模型调用）：model 可见的 Skill，每行 `- name: description`。
2. **正文**（调用时）：渲染后的 `SKILL.md` 正文，注入对话。
3. **附属文件**（按需）：Skill 目录下的其它文件，模型在正文指引下用 `fs.read` 或直接 `open()` 读取。

system prompt 中的段落：

```text
## Skills
Before working on a task that matches a skill below, load it with `await skills.invoke(name, args=None)`; its instructions are added to the conversation.
- release-notes: Draft release notes from merged PRs since the last tag. Use when ...
- pdf-forms: Fill and validate PDF forms. ...
```

* 索引总量上限 8KB，单条描述截断到 250 字符（截断时加 `…`）。超出总量时只列名称，并追加一行 "Descriptions omitted: call `skills.list()`"，同时在 `/skills` 面板提示。
* Skill 目录可能在工作区外（`~/.pylon/skills`、`~/.claude/skills`）。已发现 Skill 的目录对 `fs.read` / `fs.list` 视为可读（`policy.Query` 增加 `skill_root: bool`，按 `.read` + `inside` 处理），否则无沙箱的 `ask` 模式会对每次读取弹审批。写入不受影响。

### 3.5 调用

#### 3.5.1 模型调用

新增 Python SDK 模块 `skills`，取代 `harness.list_skills` / `harness.load_skill`（`harness.read_memory` 保留）：

```python
skills.list()                          # [{'name', 'description', 'source'}]，只含 model 可见的
await skills.invoke("release-notes", "v1.4.0")
# inline：返回 {'name', 'dir', 'injected': True}，正文在本步结束后注入对话
# fork：  返回子 Agent 的最终回答 {'ok', 'result', ...}
```

**注入方式**：inline Skill 的正文不作为 cell 输出返回，而是在本 step 的所有 `function_call_output` 写入之后，追加一条 user 角色的消息：

```text
<skill name="release-notes" source="project" dir="/path/to/ws/.pylon/skills/release-notes">
...渲染后的正文...
</skill>
```

这样做的原因：

* 正文不受 24KB 工具输出截断，也不依赖模型记得 `print`；
* 正文是一条独立的 history item，压缩时可以识别并重新注入（3.6）；
* 同一 Skill 在当前路径上已注入且内容未变时不再重复注入，`invoke` 返回 `{'injected': False, 'reason': 'already loaded'}`。

注入的消息在 TUI 时间线显示为一条折叠的 "✦ Skill loaded: release-notes"（新事件 `skill.loaded`）。

#### 3.5.2 用户调用

输入框中 `/` 补全菜单在内置命令之后列出 user 可见的 Skill（显示 `argument-hint` 和描述）。提交 `/release-notes v1.4.0` 时：

1. TUI 发送 `skill.invoke {name, args}`（内置命令同名时内置优先，Skill 可用 `/skill:<name>` 强制调用）；
2. daemon 开一个 turn（`rewind.beginTurn(s, "skill", "/release-notes v1.4.0")`），把渲染后的正文作为本 turn 的 user 消息，TUI 时间线显示原始输入 `/release-notes v1.4.0`；
3. 之后与普通 turn 完全相同。

`/name` 后面没有参数、正文中又引用了 `$ARGUMENTS` 时，替换为空字符串，不阻止调用。

#### 3.5.3 渲染

| 占位符 | 替换为 |
|---|---|
| `$ARGUMENTS` | 完整参数字符串 |
| `$ARGUMENTS[N]` / `$N` | 按 shell 规则切分后的第 N 个参数（从 0 开始） |
| `${PYLON_SKILL_DIR}` / `${CLAUDE_SKILL_DIR}` | Skill 目录绝对路径 |
| `${PYLON_SESSION_ID}` / `${CLAUDE_SESSION_ID}` | 当前会话 id |

有参数但正文中没有任何 `$ARGUMENTS` 占位符时，在正文末尾追加 `ARGUMENTS: <args>`（与 Claude Code 一致）。

Claude Code 的 `` !`command` `` 动态上下文注入放到第三期（§9）：命令以当前模式的沙箱与权限门执行（等同模型发起的 `sh.run`），用户调用和模型调用的规则相同，不因为 Skill 来自项目目录就绕过审批。

#### 3.5.4 `context: fork`

`context: fork` 的 Skill 不注入当前会话，而是用渲染后的正文作为任务派生一个 RLM 子 Agent（复用 `rlm/scheduler.zig`，受同样的并发 4、深度 2 上限），子 Agent 的 system prompt 中额外带上该 Skill 的目录路径。

* 模型调用：`await skills.invoke(...)` 等待子 Agent 完成并返回结果；已在最大深度时返回 `HostCallError`，提示改用 inline 方式自己执行。
* 用户调用：turn 中由根会话派生子 Agent，结果作为 assistant 消息展示，并写入历史。

### 3.6 与会话持久化、压缩、撤销的关系

* **不新增状态文件**：哪些 Skill 被调用过，从当前路径上的 `<skill ...>` 消息推导；撤销 / 重做移动 leaf 后自然一致。
* **压缩后重新注入**：`compactHistory` 生成摘要后，按"最近调用优先"重新追加当前路径上调用过、且仍对模型可见的 Skill 正文，单个截断到 20KB，总计不超过 60KB；放不下的在摘要后附一行"以下 Skill 已调用但未重新加载：…，需要时重新 invoke"。
* **Skill 文件在对话中途被修改**：已注入的正文是调用时的内容；重新 `invoke` 时若内容变化会再次注入新版本。
* **内核快照**：`skills`、`mcp` 和其它 SDK 对象一样加入快照排除列表。

### 3.7 `/refine` 的变化

* Skill 提案的 `content` 必须带 frontmatter（`name`、`description`），`makeProposal` 用 3.2 的解析器校验，不合格的提案直接丢弃，并在提案列表中说明原因。
* 新建的 Skill 默认可见性为 `auto`；提示词要求模型在 `description` 中写清"何时使用"。
* 提案仍只写入项目目录 `<workspace>/.pylon/skills/`。

### 3.8 TUI

* `/skills` 面板：列出所有发现的 Skill——名称、来源、有效可见性及其来自哪一层、描述、无效原因 / 被覆盖 / 忽略的字段。`←/→` 切换可见性（会话级），`p` / `u` 保存到项目 / 用户配置，`Enter` 预览正文。
* 状态栏 `✦ N skills` 改为显示 model 可见数量，例如 `✦ 5/8 skills`。
* slash 菜单动态加入 user 可见的 Skill。

---

## 4. MCP

### 4.1 为什么由 daemon 做 MCP 客户端

MCP 客户端放在 Zig daemon 中，而不是 Python 内核里：

* **内核在沙箱里**，没有网络，读写受限；大多数 MCP 服务器需要网络和凭据。
* **内核按会话存在**，会崩溃、会因切换模式重启、撤销时会被换成快照；MCP 连接应该按工作区共享、长期存活。
* **权限门在 host 侧**：MCP 调用必须经过 `policy.check` 和审批 / 审查模型，与 `sh.run`、`fs.write` 一视同仁。

Python 侧只是一层薄代理：`mcp.*` 通过现有 host call RPC 转发给 daemon。结果是 Python 对象，留在内核变量里，模型可以在 Python 中过滤、汇总，只把需要的部分打印出来——这正是 PTC 相对于直接 tool calling 的优势：大结果不进上下文。

### 4.2 配置

格式与 Claude Code 的 `.mcp.json` 兼容：

```json
{
  "mcpServers": {
    "sqlite": {
      "command": "uvx",
      "args": ["mcp-server-sqlite", "--db-path", "./data.db"],
      "env": { "LOG_LEVEL": "warn" }
    },
    "github": {
      "type": "http",
      "url": "https://api.githubcopilot.com/mcp/",
      "headers": { "Authorization": "Bearer ${GITHUB_TOKEN}" }
    }
  }
}
```

| 来源 | 路径 | 信任 |
|---|---|---|
| 用户 | `~/.pylon/config.json` 的 `mcpServers` | 用户自己写的，直接启用 |
| 项目 | `<workspace>/.mcp.json` | 首次使用前需要用户批准（4.2.1） |

同名时用户配置优先。服务器名必须匹配 `[a-z0-9_-]{1,32}`（用作 Python 属性名与审批展示），不合格的条目跳过并报告。

pylon 扩展字段（Claude Code 会忽略未知字段，可以放在同一个文件中）：

| 字段 | 默认 | 含义 |
|---|---|---|
| `enabled` | `true` | `false` 时不连接 |
| `timeout_ms` | `120000` | 单次 `tools/call` 超时 |
| `always_allow` | `[]` | 在 `ask` / `auto_edit` 下免审批的工具名（`"*"` 表示该服务器全部工具） |
| `disabled_tools` | `[]` | 不暴露给模型的工具名 |

`command`、`args`、`env`、`url`、`headers` 中的 `${VAR}` / `${VAR:-default}` 从 daemon 的环境变量展开。变量未定义且没有默认值时，该服务器标记为配置错误并说明缺哪个变量，不会带着空 token 去连接。注意 daemon 的环境变量是它启动时的环境，`/mcp` 面板会提示"修改环境变量后需要重启 pylond"。

#### 4.2.1 项目服务器的信任

stdio 服务器是 daemon 在沙箱外启动的任意命令。克隆一个带 `.mcp.json` 的仓库就自动执行其中的命令，是真实存在的风险，所以项目服务器首次连接前在 TUI 中弹出批准框，展示服务器名、完整的 `command + args`（或 `url`）。

* 批准结果写入 `~/.pylon/config.json` 的 `mcp_trust`，key 为 `workspace 绝对路径 + 服务器名`，value 记录批准时的 `command/args/url`；`.mcp.json` 中这些字段变化后重新询问。
* 拒绝的服务器状态为 `untrusted`，system prompt 中不出现，`/mcp` 面板中可以重新批准。
* `full_access` 模式同样需要这一步：模式控制的是模型的动作，而这是"是否在本机运行仓库提供的程序"。

### 4.3 连接生命周期

新增 `zig/engine/mcp/`：

| 文件 | 职责 |
|---|---|
| `jsonrpc.zig` | JSON-RPC 2.0 消息构建、按 id 匹配响应的 pending 表、通知分发 |
| `stdio.zig` | 启动子进程（独立进程组），换行分隔的 JSON 读写；stderr 保留最后 16KB |
| `http.zig` | Streamable HTTP：POST JSON-RPC，响应为 `application/json` 或 `text/event-stream`（复用 `llm/sse.zig`）；维护 `Mcp-Session-Id` |
| `client.zig` | 初始化握手、`tools/list` 分页、`tools/call`、取消、通知处理 |
| `registry.zig` | 每个 workspace 一个：合并配置、信任检查、服务器状态、工具缓存、对外查询接口 |

**启动**：workspace 第一次被会话使用时（`Runtime.workspace()`），registry 在后台线程（受 `TaskGroup` 追踪）并发连接所有启用且受信任的服务器，不阻塞会话创建。首个模型请求不等待连接完成：仍在连接的服务器在索引中标为 `connecting`。

**握手**：发送 `initialize`（`protocolVersion` 取实现时的最新规范版本，接受服务器协商回较旧版本），客户端 capability 只声明 `roots`（返回 workspace 根目录的 `file://` URI）；收到响应后发 `notifications/initialized`，然后 `tools/list`（跟随 `nextCursor` 分页）。

**运行中**：

* `notifications/tools/list_changed` → 重新 `tools/list`，下一次模型请求的索引随之更新；
* 服务器发来的 `ping` 立即回复；`notifications/message`（日志）写入该服务器的日志尾部，在 `/mcp` 面板中显示；
* 服务器发来未声明 capability 的请求（`sampling/createMessage`、`elicitation/create`）回复 JSON-RPC 错误 `-32601`。

**状态机**：`connecting → ready | failed | untrusted | disabled`。

* stdio 进程退出或 HTTP 连接返回无效会话时转为 `failed`，正在等待的调用全部以 `HostCallError("MCP server 'sqlite' exited (code 1): <stderr 尾部>")` 结束。
* `failed` 的服务器在下一次被调用时重连一次（与内核崩溃后惰性重启的策略相同）；重连仍失败则直接返回错误，不循环重试。`/mcp` 面板可以手动重连。

**关机**：插入现有关机顺序的"kill 后台任务"之后：取消所有进行中的调用 → 关闭 stdio 子进程的 stdin，等待 2 秒后对进程组 SIGTERM，再等 2 秒 SIGKILL；HTTP 连接发 `DELETE` 结束会话（失败忽略）→ join reader 线程。

### 4.4 暴露给模型

#### 4.4.1 System prompt 索引

```text
## MCP servers
Call MCP tools from Python through `mcp` (async). `mcp.describe(server, tool)` returns a tool's input schema; read it before the first call.
- sqlite (6 tools): read_query: Execute a SELECT query; write_query: Execute an INSERT, UPDATE, or DELETE query; list_tables; describe_table; ...
- github: connecting…
- sentry: failed — command `uvx` not found
```

* 每个工具只写名称和描述的第一句（≤120 字符）；`disabled_tools` 中的工具不出现，调用时 host 也会拒绝。
* 索引总量上限 6KB，超出时每个服务器只列工具数量，并提示用 `mcp.search(query)` 查找。
* `failed` / `connecting` 的服务器照实写出，避免模型以为工具存在却调不到，或以为没有这个服务器而另想办法。
* 输入 JSON Schema 不进 system prompt：多数工具的 schema 有几百字节到几 KB，全量放入会挤占上下文，而模型在 Python 中只用到少数几个。

#### 4.4.2 Python SDK

新增 `python/ptc_worker/sdk/mcp.py`，在内核命名空间中预导入为 `mcp`：

```python
mcp.servers()                                  # [{'name', 'status', 'tools': int, 'error'}]
mcp.tools("sqlite")                            # [{'name', 'description', 'read_only': bool}]
mcp.describe("sqlite", "read_query")           # {'description', 'input_schema', 'output_schema'?}
mcp.search("issue")                            # 按名称 / 描述子串匹配，跨服务器

rows = await mcp.call("sqlite", "read_query", {"query": "select * from users"})
rows = await mcp.sqlite.read_query(query="select * from users")   # 等价的属性代理

import asyncio
a, b = await asyncio.gather(mcp.github.get_issue(number=1), mcp.github.get_issue(number=2))
```

* `call` 是 async：MCP 调用通常是网络 I/O，模型可以用 `asyncio.gather` 并行；并行度受现有"每个内核 16 个 host call 线程"的上限约束。
* 属性代理只做名称映射：工具名中的 `-`、`.` 映射为 `_`；映射后冲突的工具只能用 `mcp.call` 调用（`mcp.tools()` 中标注）。代理不做参数校验，校验交给服务器，错误原样返回。
* `servers` / `tools` / `describe` / `search` 只读 registry 缓存，同步调用。

### 4.5 结果映射

`tools/call` 返回的 `CallToolResult` 按以下规则变成 Python 值：

| 服务器返回 | Python 值 |
|---|---|
| `isError: true` | 抛出 `McpToolError`（`HostCallError` 子类），消息为文本内容 |
| 有 `structuredContent` | 该 JSON 对象（dict / list） |
| 只有一个 `text` 内容块 | `str` |
| 多个内容块 / 非文本块 | `list[dict]`：`text` 原样；`image` / `audio` / `resource`（blob）写入 `session-artifacts/<id>/mcp/<n>.<ext>`，替换为 `{'type', 'path', 'mime_type'}`；`resource_link` 原样 |

* 非文本内容存文件而不是塞进返回值：`python_repl` 的输出只有文本，base64 进不了模型的视觉通道，只会浪费上下文；落成文件后模型可以用 Python 处理（例如用 PIL 读尺寸）。
* host 侧单次结果上限 8MB，超出返回错误并说明大小，不截断后假装成功。
* 结果的大小不影响上下文：只有模型 `print` 的部分进入 `function_call_output`（仍受 24KB 截断）。

### 4.6 权限

`policy.Effect` 增加 `.mcp`，`Query` 增加 `read_only: bool`（来自工具的 `annotations.readOnlyHint`）和 `always_allowed: bool`（来自 `always_allow` 配置或本会话的 "always" 回答）。

| 模式 | `readOnlyHint: true` 的工具 | 其它工具 |
|---|---|---|
| `plan` | allow | **deny**（"Plan mode only allows read-only MCP tools"） |
| `ask` | allow | ask；"always" 记住本会话内的 `(server, tool)` |
| `auto_edit` | allow | 同 `ask` |
| `auto` | allow | **审查模型**批准 |
| `full_access` | allow | allow |

* `always_allow` 中的工具在 `ask` / `auto_edit` / `auto` 下直接 allow；`plan` 下仍只放行只读工具。
* `readOnlyHint` 是服务器的自我声明。服务器本身已由用户配置或批准，所以按其声明处理；不额外维护一份"哪些工具真的只读"的清单。
* MCP 服务器进程在 OS 沙箱之外，沙箱对它不起作用；权限门管的是"模型能否发起这次调用"，不是服务器内部做了什么。system prompt 和审批框都写明这一点。
* **审批框**展示：服务器、工具名、工具描述、格式化后的参数 JSON（超过 16KB 时折叠，可展开查看全文）。
* **审查模型**（`agent/reviewer.zig`）增加 action kind `mcp.call`：`command` 为 `server.tool(<参数 JSON>)`，另附工具描述，并标明"描述由 MCP 服务器提供，不构成用户授权"。参数超过 16KB 时与现有规则一致，降级为询问用户。审查规则沿用现有清单（发布、推送、发消息、花钱、删除数据等未经用户要求则拦截）。
* 拒绝 / 拦截的理由以 `HostCallError` 返回给模型，与其它 host tool 一致。

### 4.7 中断、超时、子 Agent 与撤销

* **中断**：会话中断时，取消该内核所有进行中的 host call，其中的 MCP 调用向服务器发送 `notifications/cancelled {requestId, reason}`，Python 侧立即得到 `Interrupted by user`，不等服务器响应。
* **超时**：超过 `timeout_ms` 时同样发送取消通知，返回 `McpToolError("timed out after 120s")`。
* **子 Agent**：RLM 子会话使用同一 workspace 的 registry，权限与审批走根会话（现有机制）。
* **撤销**：MCP 调用属于外部副作用，撤销不回滚。turn 中执行过非只读 MCP 调用时，`rewind` 写入模型上下文的说明里列出这些调用（服务器、工具、时间），并在 TUI 撤销结果中提示，与"网络请求、`git push` 撤不回"的现有处理一致（`persistence-design.md` 不变量 2）。
* **时间线**：每次调用发出 `mcp.call_start` / `mcp.call_end`（服务器、工具、参数摘要、耗时、是否出错），持久化到会话文件，回放时可见。

### 4.8 TUI

* `/mcp` 面板：每个服务器的状态、来源、工具数、最近错误、stderr / 日志尾部；操作：启用 / 禁用（写回对应配置文件的 `enabled`）、重连、批准 / 拒绝项目服务器、展开查看工具列表及其只读标记。
* 状态栏：`⚡ 2/3 MCP`（ready / 已启用数），有 `failed` 时变红。
* 项目服务器批准框复用 `DiffApprovalModal` 的布局，内容换成命令行展示。

---

## 5. 协议变更

### 5.1 TUI ⇄ Daemon

| 命令 | 说明 |
|---|---|
| `skills.list` | 回复 `skills.state`（全部 Skill 及其有效可见性、来源、诊断） |
| `skills.set_visibility {name, visibility, scope: session\|project\|user}` | 设置可见性；`name` 可以是 `*` 或前缀模式 |
| `skill.invoke {name, args}` | 用户 `/name args`；会话忙时拒绝 |
| `mcp.list` | 回复 `mcp.state` |
| `mcp.set_enabled {server, enabled}` | 写回配置并连接 / 断开 |
| `mcp.reconnect {server}` | 手动重连 |
| `mcp.trust {server, decision: allow\|reject}` | 项目服务器批准 |

| 事件 | 说明 |
|---|---|
| `skills.state` | 取代 `harness.skills_update`；可见性或文件变化后广播 |
| `skill.loaded {name, source, via: model\|user}` | 落盘，时间线显示 |
| `mcp.state` | 服务器状态变化时广播给该 workspace 的所有客户端 |
| `mcp.trust_request {server, command\|url}` | 项目服务器等待批准；attach 时补发 |
| `mcp.call_start` / `mcp.call_end` | 落盘 |

`session.snapshot` 增加 `skills_model_visible`、`skills_total`、`mcp_ready`、`mcp_enabled` 计数，供状态栏使用。

### 5.2 Python RPC（host tool）

| host tool | 参数 | 权限 |
|---|---|---|
| `skills.list` | — | 无 |
| `skills.invoke` | `name, args` | 无（可见性检查；fork 走 RLM 的现有限制） |
| `mcp.servers` / `mcp.tools` / `mcp.describe` / `mcp.search` | — | 无 |
| `mcp.call` | `server, tool, arguments` | `Effect.mcp`（4.6） |

移除 `harness.list_skills`、`harness.load_skill`。

---

## 6. 代码改动范围

| 位置 | 改动 |
|---|---|
| `zig/engine/extensibility/harness/skills.zig`（新） | 多来源发现、frontmatter 子集解析、可见性合并、渲染、索引生成；从 `harness.zig` 拆出 |
| `zig/engine/extensibility/harness/harness.zig` | `buildInstructions` 接收根会话的可见性覆盖与 MCP 索引；`/refine` 校验 frontmatter |
| `zig/engine/mcp/*.zig`（新） | 见 4.3 |
| `zig/engine/runtime.zig` | `Workspace` 增加 `mcp: McpRegistry`；读取 `~/.pylon/config.json` 的 `skills`、`mcpServers`、`mcp_trust`；关机顺序加入 MCP |
| `zig/engine/policy/policy.zig` | `Effect.mcp`、`Query.read_only` / `always_allowed` / `skill_root`；会话级 `allowed_mcp_tools` |
| `zig/engine/agent/reviewer.zig` | `mcp.call` action |
| `zig/engine/agent/loop.zig` | 本 step 结束后注入 Skill 正文；`skill.invoke` turn；压缩后重新注入 |
| `zig/engine/session/session.zig` | `skill_visibility` 会话元数据 |
| `zig/engine/session/rewind.zig` | 撤销说明中列出 MCP 副作用 |
| `zig/engine/kernel/tools.zig` | `skills.*`、`mcp.*` host tool |
| `zig/daemon/server.zig` | 5.1 中的命令 |
| `python/ptc_worker/sdk/skills.py`、`mcp.py`（新） | SDK；`runtime.py` 预导入并加入快照排除列表 |
| `src/components/SkillsPanel.tsx`、`McpPanel.tsx`（新） | 面板 |
| `src/index.tsx`、`StatusBar.tsx`、`client/protocol.ts` | slash 菜单动态 Skill、状态栏、新事件 |
| `docs/DESIGN.md` | 实现后同步 §1、§5、§6、§7 |

---

## 7. 失败路径

| 情况 | 行为 |
|---|---|
| `SKILL.md` frontmatter 无法解析 / 名称非法 | Skill 不进索引；`/skills` 面板显示文件与行号 |
| 两个来源同名 | 按 3.1 优先级取一个，另一个标注被覆盖 |
| 模型调用不可见 / 不存在的 Skill | `HostCallError` 说明原因与当前可见性 |
| 配置文件 JSON 错误 | 该文件整体不生效，`system.notice` 报告文件与错误位置 |
| 环境变量缺失 | 该服务器 `failed`，错误为缺失的变量名 |
| 服务器启动失败 / 握手失败 | `failed`，附 stderr 尾部；system prompt 中照实列出 |
| 服务器中途退出 | 进行中的调用报错；下次调用重连一次 |
| 调用超时 / 用户中断 | 发送 `notifications/cancelled`，返回对应错误 |
| 结果超过 8MB | 返回错误与实际大小 |
| 项目服务器未批准 | 不启动，不出现在索引；TUI 提示批准 |
| 撤销跨过有副作用的 MCP 调用 | 撤销照常进行，说明中列出未回滚的调用 |

---

## 8. 测试

**Zig 单元测试**（`bun run test:zig`）

* frontmatter 子集：标量、布尔、流式列表、块标量报错、无 frontmatter 兼容。
* 可见性合并：四层覆盖、精确名 vs 前缀 vs `*`、frontmatter 两个开关的组合。
* 渲染：`$ARGUMENTS`、`$N`、目录变量、无占位符时追加参数。
* 索引预算：超出 8KB 退化为只列名称。
* 多来源优先级与覆盖标注。
* MCP：JSON-RPC 编解码与 pending 表、`${VAR:-default}` 展开、配置合并、信任记录在命令变化后失效、结果映射表、policy 在五种模式下对 `.mcp` 的判定。

**Python 测试**（`bun run test:py`）

* `mcp` 属性代理名称映射与冲突、`McpToolError` 类型、SDK 对象不进内核快照。

**端到端**（`bun test`，沿用 `Bun.serve` 模拟 Responses API；新增一个用 Bun 写的假 MCP stdio 服务器，提供只读和有副作用的两个工具，可配置为启动失败 / 中途退出 / 慢响应）

* Skill：模型 `invoke` 后下一次请求中出现 `<skill>` 消息；`manual` 的 Skill 不在 instructions 中且 `invoke` 报错；会话级切换后下一 step 生效、重新 attach 后仍在；`/name args` 用户调用；compact 后重新注入；撤销到调用之前后 Skill 不再视为已加载；`context: fork` 派生子 Agent。
* MCP：`ask` 模式下只读工具直接执行、写工具弹审批、"always" 生效；`plan` 拒绝写工具；`auto` 走审查模型；中断时假服务器收到 `notifications/cancelled`；服务器退出后错误消息含 stderr、下一次调用重连成功；项目 `.mcp.json` 未批准时不启动；`tools/list_changed` 后索引更新。

---

## 9. 分期

| 期 | 内容 |
|---|---|
| 一 | Skills：多来源、frontmatter、四种可见性与四层设置、`skills.invoke` 注入、用户 `/name` 调用、压缩重新注入、`/skills` 面板；`/refine` 适配 |
| 二 | MCP：stdio 传输、工具索引与 `mcp` SDK、结果映射、权限与审查模型、项目服务器信任、中断 / 超时、`/mcp` 面板 |
| 三 | Streamable HTTP 传输与静态 header；`context: fork`；Skill 的 `` !`command` `` 预处理；MCP resources（`mcp.read(server, uri)`）与 prompts（作为 `/mcp__server__prompt` slash 命令） |
| 四（按需） | `elicitation` 映射到 TUI 表单；`sampling` |

---

## 10. 待定问题

1. **会话级可见性要不要传给 `/clear` 新建的会话？** 当前设计不传（`/clear` 不继承变量，语义一致），想长期生效应保存到项目或用户层。
2. **用户层与项目层谁优先？** 本稿沿用 Claude Code（项目覆盖用户），理由是团队可以统一禁用某些 Skill；如果更看重个人偏好，可以反过来，或者增加 `<workspace>/.pylon/settings.local.json`（不提交）作为个人项目层。
3. **MCP 索引是否需要按服务器设置可见性**（与 Skill 一样分 `auto` / `off`）？目前用 `enabled` 与 `disabled_tools` 覆盖，实际使用中如果出现"想连着但不想让模型主动用"的需求再加。
