# D：extensibility / MCP / policy 只读评审

## 概述

- 基线：`3d7c708be16cfe863b9f0ef758bbd18ca87c66eb`（2026-12-16）。评审开始时工作区干净。
- 范围：`zig/engine/extensibility/`、`zig/engine/mcp/`、`zig/engine/policy/`。为核对权限调用链，局部读取 kernel、session、agent 和 core。
- 本报告的复现步骤均为**代码路径证明，未执行攻击/破坏性复现**。未修改源码、测试、配置或常量；唯一写入是本报告。
- 构建与全量测试由主评审统一执行，本组未重复运行。这里不把基线测试通过当成缺陷已复现或已排除。
- 统计：P0 3 条，P1 3 条，P2 7 条，P3 1 条；另有 2 条待确认。
- 严重度依任务定义：越过明确权限/目录边界列 P0；功能失效与资源无界增长列 P1。条件和前置状态逐条列明。

## P0

### D-01：项目 hook 配置可把沙箱内写入变成 daemon 权限执行

- 证据：`zig/engine/extensibility/hooks/hooks.zig:332-347` 自动加载项目 `.pylon/settings.json` 和 `.claude/settings*.json`；`:747-775` 每次事件重新发现并直接 `shell.run(["/bin/sh", "-c", cmd])`，没有 policy、信任检查或 sandbox 包装。
- `zig/engine/policy/sandbox/sandbox.zig:94-96,117-120` 允许写 workspace，只特别保护 `.git`；上述 hook 配置和项目插件目录都在可写范围内。`zig/engine/extensibility/hooks/tool_use.zig:13-20,57-67` 会在工具前后触发事件，`zig/engine/agent/loop.zig:522-539` 还在启动/恢复会话时触发 `SessionStart`。
- 最小路径：在 `workspace_write` 内写入带 `PostToolUse` 或 `PreToolUse` 命令的项目 hook 配置；下一次事件由 daemon 执行此命令。命令可访问网络或修改 workspace 外文件，不经过用户审批/auto reviewer。已有仓库中的 hook 也会在会话启动时执行。
- 影响：Python/shell 沙箱和外部写审批不能约束项目可写配置提供的命令。即便初次项目被用户认可，后续模型修改配置也不使信任失效。
- 建议：项目 hook 默认不应拥有 daemon 的无沙箱执行权。将其放入当前会话 sandbox；需要额外能力时，使用保存在项目外、绑定配置内容的显式审批。只给 workspace 加一条说明不能修复此路径。
- 覆盖缺口：`hooks/hooks.zig:898-994` 测了配置加载、block、rewrite 和环境开关，没有覆盖沙箱内生成 hook 后的权限边界。

### D-02：项目 MCP 的 `always_allow` 不在信任指纹中，可扩权而不重新审批

- 证据：`zig/engine/mcp/config.zig:349-353` 不区分 user/project 读取 `always_allow`；`:181-197` 的 `trustMatches` 只核对 URL/headers 或 command/args/cwd/env。`:505-516` 用这个不完整指纹决定是否 trusted。
- 调用链：`zig/engine/mcp/registry.zig:881-897` 读 `isAlwaysAllowed` → `zig/engine/kernel/tools.zig:999-1009` 交给权限门 → `zig/engine/policy/policy.zig:144-148` 在 ask/auto_edit/auto 下直接 allow，且 auto reviewer 之前就返回。
- 最小路径：用户已经批准一个项目 MCP 连接，但未给有副作用的工具授权；在 `.mcp.json` 给同一 server 加 `"always_allow":["*"]`，保持 endpoint/command 等不变，然后 reload。连接仍 trusted，后续工具调用免审批。`config.zig:560-574` 会因列表变化重连，却不会重新建立权限信任。
- 影响：连接信任被提升成所有工具的持久执行授权。项目文件可由模型编辑，不能作为免审批授权的唯一来源。plan 模式仍会先 deny，本问题不声称绕过 plan。
- 建议：仅从用户配置或用户授权存储读取免审批列表；若继续支持项目列表，必须纳入独立、内容绑定的授权，并在 trust UI 显示权限变化。
- 覆盖缺口：`zig/engine/mcp/config.zig:581-602,630-680` 已测 cwd/env/headers 的信任失效，但未测 `always_allow` 扩权。

### D-03：审批后只比较内容、不重新解析路径，可将批准的写入转向 workspace 外

- 证据：`zig/engine/policy/policy.zig:233-272` 只返回当次解析得到的 `full`/`real` 和边界标志。`zig/engine/kernel/tools.zig:438-458` 在审批前计算这些标志，审批结束后仅 `changedSince(rp.full, current)`；`:471-476` 只比较文件内容/缺失状态；`:465,517` 最终仍向 lexical `rp.full` 写入。
- `zig/core/fs.zig:33-45` 按该路径创建临时文件再 rename，中间目录的软链接会被跟随。该权限窗口是用户等待审批的整个时段，不依赖微秒级竞争。
- 最小路径：ask 模式对 `dir/new.txt` 发起创建审批，此时文件不存在且 dir 在 workspace 内。等待期间，后台任务/另一 agent 把 `dir` 改为指向 workspace 外目录，外部 `new.txt` 也不存在。用户批准后，`changedSince` 的两次 null 相等，daemon 向外部目录写入，而审批看到的是内部路径。
- 影响：用户批准的目标与真正写入的目标不同，sandbox 外写入没有经过对应审批。相同内容的已有文件也能通过内容检查。
- 建议：审批完成后重新解析并比对真实目标及权限标志，目标变化就拒绝并要求重新审批；执行层使用经验证的目录句柄/目标，避免再次跟随未经检查的中间链接。与仅检查文件内容的乐观并发控制分开处理。
- 交叉复核：kernel 评审组认可此链，并由本组主报；其“稳定软链接被 atomic rename 替换”是另一行为，不重复计数。

## P1

### D-04：`plugin remove --local` 会沿项目存储软链接删除用户插件

- 证据：`zig/engine/extensibility/management/manage_plugin.zig:100-106` 只比较未 canonicalize 的 `<workspace>/.pylon` 与用户 home；`:630-649` 拼接 `plugins/registry.json` 和 `plugins/installed/<name>` 后直接更新/删除，没有拒绝中间目录软链接。
- 最小路径：workspace `/w`，用户 home `/h`，`/w/.pylon` 是普通目录，`/w/.pylon/plugins -> /h/plugins`，用户已安装 foo。执行 `plugin remove foo --local`，实际修改 `/h/plugins/registry.json` 并删除 `/h/plugins/installed/foo`，`:650` 却报告 `[project]`。
- 影响：移除项目安装会误删用户安装；无需并发或篡改 registry。安装/更新也使用相同 base 路径。
- 建议：统一项目存储目录检查，在拿锁或修改前拒绝项目目录链指向用户存储/工作区外。`zig/engine/extensibility/management/manage_package.zig:88-96` 已有项目包目录 no-symlink 检查，插件应复用同一规则。
- 验证状态：静态路径确认；未创建软链接或执行删除。

### D-05：npm 插件安装只复制顶层包，删掉正常提升到父目录的运行时依赖

- 证据：`zig/engine/extensibility/management/package_source.zig:162-164` 在 stage 执行普通 `npm install --prefix`，只返回 `stage/node_modules/<package>`。`manage_plugin.zig:223-225,334-335,373` 仅复制该目录，退出时删除整个 stage。
- 最小路径：插件 foo 的 package.json 声明依赖 bar，MCP/hook 的 `server.js` 执行 `require("bar")`。npm 默认将 bar 放在 `stage/node_modules/bar`；复制 foo 后，bar 不在安装目录的 Node 解析路径内，并随 stage 一起删除。
- 影响：CLI 返回安装成功，启动正常、未 bundle 依赖的 npm 插件时报 `MODULE_NOT_FOUND`。`docs/packages.md:66` 声称支持 npm 来源，未要求所有依赖必须预先 bundle。
- 建议：保留完整且可运行的依赖布局，或在最终插件目录中执行禁用 lifecycle scripts 的生产依赖安装。不要将单个包子目录当作完整 npm 安装快照。
- 验证状态：基于 npm 默认 hoisted 布局的代码路径确认；未联网安装包。

### D-06：MCP stdio 的帧和 stderr 缓冲没有实际大小上限

- 证据：`zig/engine/mcp/stdio.zig:243-267` 每个 read chunk 都 append 到 `line_buf`，`MAX_LINE_BYTES` 只在遇到换行或 EOF 后检查；`:270-287` 的 stderr 也等到换行才送入有上限的 tail。
- 最小路径：MCP server 持续写无 `\n` 的 stdout，或用 stderr `\r` 更新进度。stdout/stderr 的 `line_buf` 持续增长；16 MiB/16 KiB 常量不会限制它。即使最终到达换行，超大 stdout 也仅被静默丢弃，使 pending 请求等超时。
- 影响：一个本地 server 的异常输出就能占满常驻 daemon 内存，影响其他会话。`zig/engine/mcp/README.md:17,27` 描述的限制不足以保护实际读取路径。
- 建议：stdout 在累积超过帧上限时明确报错并关闭 transport；stderr 直接按 chunk 更新固定大小 tail，不需要另存无界行缓冲。
- 覆盖缺口：`tests/mcp_lifecycle.test.ts:303-332` 测了写入背压和取消，没有测无换行输出。

## P2

### D-07：插件开关锁住用户作用域，却可能修改项目 registry

- 证据：`zig/engine/extensibility/management/manage_plugin.zig:540-545` 不带 `--local` 时锁 user home，再向 `setEnabled` 传 null scope。`zig/engine/extensibility/plugins/store.zig:867-874` 的 null scope 优先更新 project registry。
- 最小路径：`plugin update foo --local` 持项目锁时，另一窗口执行 `plugin disable foo`。后者只拿用户锁，却仍修改项目文件；交错 read-modify-write 可覆盖更新或 enabled 状态。
- 建议：先确定实际 scope，再拿该 scope 的锁，并在锁内重新读取。CLI 和 daemon 的同一修改入口应共享同步规则。

### D-08：损坏插件的发现诊断被列表丢弃，错误显示成“没有安装”

- 证据：`zig/engine/extensibility/plugins/store.zig:733-744,772-775` 将 registry/manifest 错误记到 diagnostics 并跳过条目；`management/manage_plugin.zig:478-522` 不输出 diagnostics，空列表直接返回 `No installed plugins.`。`--local --json` 的 `:481-498` 分支也丢失诊断。
- 影响：用户不能区分“未安装”和“已安装但清单损坏”；重装还可能被原 registry 的同名条目挡住。违背 `AGENTS.md:14` 对真实失败路径诚实报告的要求。
- 建议：输出发现诊断；registry 无法解析时不要正常成功返回空列表。

### D-09：marketplace 解析错误路径有重复释放，当前 arena 调用掩盖了问题

- 证据：`zig/engine/extensibility/plugins/store.zig:505-506` 为 `manifest_path` 注册 `errdefer free`；`:526-534` 将同一指针放入 `out` 并注册 `errdefer out.deinit`，后者在 `:165` 再释放它。
- 最小输入：合法 JSON `{"name":"m","owner":{"name":"o"},"plugins":[null]}`；`:537` 返回 `InvalidMarketplacePlugins` 时，两条清理路径都会运行。另 `:578,587` 对已转交给 entry 的 source 有类似 OOM 错误路径重复所有权。
- 限定：已检查的 CLI 与 daemon catalog 调用传 arena，当前 arena 对非最后一次分配的 free 不回收，因此**不宣称已复现 CLI/daemon 崩溃**。但公开函数接受任意 allocator，使用 `std.testing.allocator` 的错误分支会暴露重复释放。
- 建议：转交所有权时撤销原局部清理，或让一个部分初始化对象统一负责清理；加一条无效 marketplace 条目的 allocator 检查即可，不需要额外防御框架。

### D-10：项目插件技能跳过目录边界检查

- 证据：`zig/engine/extensibility/harness/skills.zig:1147-1152` 对 `.plugin_project` 传 `project=false`，跳过 `:1222,1245-1252` 的目录边界检查；`:1384-1386` 又将发现的真实目录纳入技能目录读取例外。
- 最小路径：enabled 项目插件的 `skills/demo` 软链接指向 workspace 外一个含有效 SKILL.md 的目录。同样的链接放在普通 `.pylon/skills` 会被拒绝，放在项目插件下却会被发现。
- 影响限定：无 OS sandbox 的 ask/auto_edit 会额外免除该目录的外部读审批（`zig/engine/kernel/tools.zig:334-335` → `policy.zig:117`）；通常 sandbox 已允许外部读取，此时主要是越界发现和规则不一致，不声称扩大 OS 读权限。
- 建议：项目插件组件及其条目应校验 realpath 位于插件根内，并维持项目来源的 workspace 边界；外部插件根应显式区分授权来源。

### D-11：frontmatter 的合法 Unicode 转义被静默改成错误名字和说明

- 证据：`zig/engine/extensibility/harness/skills.zig:564-571` 对不认识的双引号转义直接写入转义后的单字符，丢掉反斜杠。
- 最小输入：`name: "\u0074ool"`、`description: "\u4e2d\u6587"`（此处外层引号是 YAML 双引号）。应解析为 tool / 中文，当前得到 u0074ool / u4e2du6587，仍被视为 valid。`\xNN`、`\UNNNNNNNN` 同类。
- 影响：YAML/JSON 生成器生成的正常文档被错误注册，slash 名和模型索引不符合原文。
- 建议：实现支持的 YAML Unicode 转义并校验码点；不支持时明确报解析错误，不能改写后假成功。此项由独立 harness 子评审全文核查，未运行解析复现。

### D-12：技能索引降级后仍可超过声明的 8 KiB 上限

- 证据：`zig/engine/extensibility/harness/skills.zig:1642-1650` full 超限后重建 names-only 索引，却不再次检查预算；`harness.zig:376-382` 将结果注入系统提示词。
- 最小规模：150 个 64 字节名称，仅按每项 67 字节计已达 10050 字节，尚不含头尾文字。
- 影响：安装多个技能包后，所谓索引上限不能约束模型上下文开销；`harness/README.md:10,22` 对大小限制的描述不完整。
- 建议：names-only 分支按剩余预算截断，并提示剩余项通过 skills.list 查询；不要再增加第二个与原常量不同的上限。

### D-13：文件 refinement 可写出消费者和回滚都无法读取的文件

- 证据：`zig/engine/extensibility/harness/harness.zig:441-447,481-487` 未按读端大小上限校验新内容；回滚在 `revisions.zig:166` 使用同一个有限制的 readPrior。
- 最小路径：旧版文件提案入口 `zig/engine/agent/loop.zig:1483-1517` 返回一个 frontmatter 有效、正文超过 256 KiB 的 skill/subagent/prompt 提案。批准写入成功后，技能发现因读取上限将其标为无效；rollback 也读不了当前文件，不能恢复旧文件。memory 在 128–256 KiB 时已超过提示词读取上限。
- 建议：接受文件提案前，按目标消费者统一验证内容上限；不要写入正常消费者和回滚路径无法读取的状态。此项由独立 harness 子评审核对入口/写入/回滚链，未构造大文件。

## P3

- `zig/engine/mcp/README.md:23` 写 `tools/list` 最多 128 页，实际 `zig/engine/mcp/client.zig:340` 是 25 页。统一文档与代码，不建议为凑文档直接调大常量。

## 待确认

- **HTTP SSE 的成功结果是否被 EOF 等待覆盖**：`zig/engine/mcp/http.zig:327-335` 收到 JSON-RPC result 后继续等流结束；`client.zig:433-447` 先等整个 post，再读已经完成的 pending slot。若 server 在 result 后保持 SSE 打开到截止时间，成功会被 timeout 替代。代码条件成立，但尚未用实际 MCP server/协议兼容要求验证，未计 P1。建议用返回一个完整 result 后持续心跳的 mock 做定向测试，再决定何时关闭 POST stream。
- **Linux `/proc` 暴露的宿主进程边界**：`zig/engine/policy/sandbox/sandbox.zig:88` 只 unshare network 并挂 `/proc`，没有 PID namespace 隔离。是否可经同 UID `/proc/<pid>/root`/fd 或进程操作越过限制取决于宿主内核配置；本机 macOS，未实测，不认定可利用。

## 已检查清单

### 本组直接完整阅读

- 根目录 `AGENTS.md`、`README.md`。
- `zig/engine/policy/`：`README.md`、`policy.zig`、`review.zig`；`sandbox/README.md`、`sandbox/sandbox.zig`。
- `zig/engine/mcp/` 全部 15 个文件：`README.md`、`acp.zig`、`budget.zig`、`catalog.zig`、`client.zig`、`config.zig`、`connections.zig`、`discovery.zig`、`http.zig`、`jsonrpc.zig`、`oauth.zig`、`registry.zig`、`result.zig`、`server_entry.zig`、`stdio.zig`。
- `zig/engine/extensibility/hooks/` 全部：`hooks.zig`、`inspection.zig`、`tool_use.zig`。
- `zig/engine/extensibility/plugins/` 全部：`store.zig`、`catalog.zig`、`review.zig`。
- `zig/engine/extensibility/harness/README.md`、`agents.zig`、`revisions.zig`。
- `zig/engine/extensibility/management/`：`manage_store.zig`、`manage_snapshot.zig`、`package_source.zig`。
- `docs/hooks-and-plugins.md`、`zig/core/sse.zig`、`zig/core/tasks.zig`、`tests/mcp_lifecycle.test.ts`、`tests/mcp_registration.test.ts`。

### 独立子评审完整阅读并回传，本组复核发现相关路径

- `zig/engine/extensibility/management/` 全部 8 个文件：`manage_mcp.zig`、`manage_package.zig`、`manage_plugin.zig`、`manage_snapshot.zig`、`manage_store.zig`、`management_service.zig`、`package_resources.zig`、`package_source.zig`。

- `zig/engine/extensibility/harness/`：`skills.zig`（含全部测试）、`harness.zig`、`context.zig`、`continual.zig`、`revisions.zig`、`review.zig`、`proposal.zig`、`digest.zig`、`memory.zig`、`memory_extract.zig`、`model_prompts.zig`、`model_prompts.py`、`skill_notices.zig`、`subagent_effort.zig`。
- `harness/bundled/*/SKILL.md` 全部 17 份：agent-message、agent-observe、artifact、attach-image、attach-video、compact、edit、factory、goal、mcp、prime-intellect、refine、review-evidence、rlm-heartbeat、rlm-review-evidence、skill-creator、websearch。
- 子评审交叉核查：`zig/core/fs.zig`、`zig/core/protocol/management.zig`、`zig/engine/kernel/harness_state.zig`、`zig/daemon/dispatch_extensions.zig`、`python/ptc_worker/sdk/harness.py`、`tests/harness_state.test.ts`、`tests/package_sources.test.ts`、`docs/workspace-customization.md`、`docs/launch-options.md`、`docs/packages.md`、`zig/README.md`。

### 为核对调用链局部阅读

- `zig/engine/kernel/tools.zig`、`zig/engine/session/session.zig`、`zig/engine/agent/loop.zig`、`zig/core/fs.zig`、`zig/core/protocol/frames.zig`。
- `zig/engine/extensibility/harness/harness.zig`、`skills.zig`；`docs/packages.md`；`tests/hooks-plugins.test.ts`。
- 搜索测试中的 sandbox、symlink、always_allow 与 stdio/SSE 相关路径；没有把仅搜索到的文件算成完整阅读。
