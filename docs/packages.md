# 能力包、插件和资源开关

## 选择安装来源

```sh
pylon-agent package install ./toolkit
pylon-agent package install npm:@team/notes@1.2.0
pylon-agent package install git:github.com/team/recipes@release
pylon-agent package install https://example.org/team/recipes.git
pylon-agent package list --json
pylon-agent package update
pylon-agent package update npm:@team/notes
pylon-agent package remove npm:@team/notes
```

以上命令展示来源格式。运行前换成自己信任的包。HTTP、HTTPS、SSH 和 file URL 交给 Git 克隆，支持 `git@host:org/repo`。URL 需要指向 Git 仓库。分支、标签和提交可写在仓库路径后的 `@ref`。npm 使用本机 npm 和已有的 registry 设置，在独立临时前缀中安装，关闭安装脚本、审计和锁文件写入。Git 和 npm 通过参数数组调用。缺少可执行文件、下载失败、无效引用或资源冲突都会报错。

本地目录可提供 `skills/<name>/SKILL.md`、`prompts/<name>.md` 和 `themes/<name>.json`。也可以安装单个技能目录或 Markdown 提示词文件。包的 `package.json` 中有 `pi` 对象时只收集声明的资源。例如下面的配置会排除草稿。

```json
{
  "pi": {
    "skills": ["tools/skills"],
    "prompts": ["templates/**/*.md", "!draft.md"],
    "themes": ["palette/river.json"]
  }
}
```

匹配支持 `*`、`?`、`**` 和 `!`、`-`、`+` 覆盖项。资源按名称发布，同名冲突会中止变更。独立 Markdown 技能会转为同名目录中的 SKILL.md。为避免快照将检出目录外的文件带入本地，直接 Git 来源遇到符号链接会报错。

## 快照与更新

安装和移除默认操作 `PYLON_HOME`，传 `--local` 只操作当前工作区的 `.pylon`。保留 Pylon 的项目安装能力。列出和更新默认包含两个作用域，传 `--local` 仅处理项目。列表 JSON 的 `packages` 中每项提供 `source`、`scope`、`kind`、`pinned`、`path` 和 `resources`。

更新和移除按 npm 包名或 Git 主机与仓库路径查找，匹配时忽略版本、ref 和末尾的 .git。带版本或 ref 的包会显示为 pinned，更新时跳过。换版本先移除再安装。未固定版本的包从原始来源重新取快照。移除支持 `uninstall`，不需要访问原始来源。

快照和 receipt 保存在对应作用域的 `packages/<sha256(source)>`，资源目录通过链接引用快照。项目链接可随工作区移动。更新遇到已编辑的项目资源会保留旧快照并提示处理。移除时保留手动替换的条目和已修改的项目资源。下载或发布失败后可通过 list 和原文件核查状态。

## 管理资源

```sh
pylon-agent config
pylon-agent config list --json
pylon-agent config disable project/prompts/notes.md
pylon-agent config enable project/prompts/notes.md
pylon-agent config toggle builtin/skills/review-evidence
```

在终端中 `config` 显示带编号的勾选列表，输入序号切换，回车退出。管道中直接列出资源。JSON 返回 `resources`，每项包含 `id`、`scope`、`kind`、`name`、`source`、`path`、`enabled`。使用列表给出的完整 ID 区分作用域。禁用记录在用户或项目的 `resources.json` 中，按 ID 生效，不改动包快照。内置技能使用用户设置。同名资源重新安装后沿用其开关。

在 TUI 中使用 `/config resources`，方向键选择、Enter 切换、r 刷新。技能和提示词变更后面板请求 `workspace.reload`，主题切换会重读可用主题。用 `/theme NAME` 选择主题。外部 CLI 修改后可用 `/reload` 重新发现技能、主题和快捷键。`/config` 仍配置 API。

## 插件和搜索

```sh
pylon-agent plugin marketplace add ./market
pylon-agent plugin search lint --json
pylon-agent plugin install editor@local-tools
pylon-agent plugin list --json
pylon-agent plugin disable editor
pylon-agent plugin update editor
pylon-agent plugin remove editor
```

直接安装也支持 Git 和 npm 来源，需要有插件清单。插件可能提供命令、hooks 和 MCP 服务，安装前要审查来源。固定版本的直装插件跳过更新。插件仍按清单里的名称管理，可用 `--local` 指定项目。

`/plugins [搜索词]` 打开可编辑的搜索面板。例如先注册上面的本地市场，再用 `/plugins lint` 查找插件。搜索只读取本地注册市场的清单、已安装插件和已配置的 MCP 连接，不请求外部市场服务。用 ↑/↓ 选择，Ctrl+R 刷新，Esc 关闭。

| 搜索结果 | 操作 |
| --- | --- |
| `editor@local-tools  [catalog]` | Enter 查看安装来源和范围。默认安装到用户目录，Tab 切换为项目范围。确认后安装并启用。 |
| `editor  [project · on]` 或 `[user · off]` | Enter 启用或停用所选范围的插件。Delete 移除这个范围的安装副本和注册记录，保留原始来源。 |
| `[MCP · user]` 或 `[MCP · project]` | Enter 启停外部连接。面板显示实时连接状态和失败原因。项目授权、凭据及重连仍通过 MCP 流程处理，Delete 不会删除连接。 |

每个面板变更都需要在确认框中按 **y**。按 **n** 或 **Esc** 放弃并返回搜索结果。确认后关闭面板不会中断正在执行的 CLI 操作。安装前请核对插件和市场名称，插件可提供钩子、命令和 MCP 服务。本地市场也可以声明 Git 来源，确认安装这类条目后可能发起网络请求。启用 MCP 连接可能启动沙箱外的进程或连接服务端。

安装和移除在后台调用同一套原生 `pylon-agent plugin` 命令，项目范围使用 `--local`。面板只安装选中的完整 `名称@市场`，不将搜索文本当作路径或下载地址，不强制覆盖已有安装。完整名称优先查注册市场，若工作区存在同名目录，命令行可用 `./名称@市场` 显式选择本地目录。市场条目和插件清单的名称必须一致。

操作完成后面板保留搜索词，刷新插件、技能和 MCP 状态。按市场关键词搜到的插件安装后也会直接显示为已安装。CLI、配置写入或资源重载失败时请查看面板中的错误和刷新后的实际状态。若在其他终端修改了安装，使用 Ctrl+R 重读列表，使用 `/reload` 重载工作区。`/plugins list`、`/plugins enable NAME [user|project]` 和 `/plugins disable NAME [user|project]` 继续可用。

协议沿用 `plugins.list` 和 `plugins.state`。省略 `search` 返回原有插件和诊断。传入字符串（含空串）时返回筛选后的 `plugins`、`diagnostics`、`search` 和市场命中 `catalog`。每条命中的可选 `source_kind` 表示 `local`、`git` 或 `git_subdir`。TUI 通过 `mcp.list` 获取服务，通过 `plugins.set_enabled` 和 `mcp.set_enabled` 写入启停状态，通过 `workspace.reload` 重载安装或移除后的资源。

Prime Agent `35ca7fa` 在 `crates/pa-tui/src/session_ui/commands.rs` 中把 `/plugins` 接到 MCP 目录并预填搜索词，在同目录的 `auth.rs` 中处理连接登录。Pylon 在这个搜索入口中加入了本机插件管理，连接授权仍由单独的 MCP 流程处理。
