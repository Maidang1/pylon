# 审查与改进会话环境

当同一个问题反复出现，或用户纠正了一项可复用的偏好时，可以用 `/refine` 从当前对话提取候选改动。先检查证据和适用范围，再决定是否保存。密钥、单次日志和未验证的推断不适合写入。

## 审查一次改动

1. 在已有对话中运行 `/refine` 或 `/refine run`。可追加本次审查要求，例如 `/refine 只检查测试遗漏`。需要跨会话复用时用 `/refine --global 优先检查代码审查偏好`。要求只影响本次提案，仍需逐条批准。
2. 模型根据最近的会话记录、当前条目和已有修订提出改动。每条建议都有单独的 ID。审查面板显示目标、原因、预期结果和差异。方向键切换条目，PgUp 与 PgDn 查看差异。Enter 或 y 批准，n 拒绝，Esc 关闭面板。尚未批准的内容不会写入。新一轮审查会替换旧的待审列表。
3. 用 `/refine history` 查看已保存的修订。复制 `refine_` 开头的修订 ID，运行 `/refine rollback ID`，审查逆向差异并批准。回滚本身也会写一条修订。若当前条目已发生变化，先处理较新的修订。重复回滚会收到 `AlreadyRestored`。
4. 用 `/system-prompt` 或下一轮对话确认摘要已刷新。完整条目可通过内核读取。普通模型请求合并本会话和用户条目，按类型各展示至多 3 条，每条正文最多 140 个字符，另附最近 10 条事件。超过上限时根据活跃目标和最近的消息对候选项排序。摘要在缓存前缀之后生成。

| 类型 | 适用场景 | 生效方式 |
| --- | --- | --- |
| `memory` | 可复用事实、偏好 | 检索和模型摘要，与原有项目记忆库分开 |
| `prompt` | 行为补充说明 | 追加到当前上下文，禁止修改 `base_system_prompt` |
| `skill` | 已验证的 Python 调用 | 记录模块、可调用对象和参数说明。调用前检查运行环境，保存条目不会安装模块 |
| `subagent` | 有明确委派边界的角色 | 通过 `await rlm.spawn("任务", agent="local:reader")` 使用定义正文 |

同名角色优先使用常规 agent 定义，再查本会话，最后查用户条目。使用 `local:ID` 或 `global:ID` 可显式选择作用域。Factory 运行规格沿用独立的根会话注册表，使用 `rlm.harness.create_factory` 等接口管理。

## 压缩后自动改进

**默认关闭。** 在 TUI 输入 `/refine auto` 或 `/refine auto status` 查看用户开关和当前会话的等待、执行状态。运行 `/refine auto on` 同意在压缩成功后额外使用模型，可能产生费用。每次调用前都会显示模型、费用风险、保存方式和关闭命令。运行 `/refine auto off` 会关闭用户开关，取消本 daemon 内的自动任务并撤销未批准的自动提案。已经发出的请求仍可能计费，已保存的修订可用 `/refine history` 查找并回滚。

也可以在用户目录 `PYLON_HOME/settings.json` 中设置以下字段。项目配置不能开启后台请求。关闭 `harnessRefinements` 总开关后，自动改进也随之停用。

状态中的 `pending` 表示已有压缩等待处理，`running` 表示后台任务尚未结束，`cooldownRemainingMs` 是当前会话剩余的冷却时间。即使用户已开启，`notices=false` 时也不会发起后台请求。直接修改配置文件后，下一次调度、发送请求或保存结果前会复查设置。要马上中断正在执行的请求，使用 `/refine auto off`。

```json
{
  "autoRefine": {
    "enabled": false,
    "compact": true,
    "cooldownMs": 1200000,
    "turnInterval": 25
  }
}
```

- `enabled` 和 `compact` 都为 true 时，手动压缩、超过上下文阈值后的自动压缩和超限恢复压缩均可触发。空会话、失败或取消的压缩不会产生新任务。压缩阈值沿用当前模型和上下文预算。
- 复用 Prime `35ca7fa` 的 daemon 触发规则。每次尝试均开始默认 20 分钟的会话冷却，失败、空结果和已开始后被取消的调用也计入。设置 `cooldownMs` 为 0 可取消冷却。期间多次压缩合并成一个等待标记，等下一次会话空闲边界再检查。没有后台计时器或指数重试。`turnInterval` 最小为 1，保留为兼容配置，普通对话达到指定次数不会触发请求。等待标记和冷却只存在于当前 daemon 的内存中。
- 只有已连接支持费用提示和审查的客户端、允许写入的持久根会话才会执行。离线、临时、已归档、Factory 驱动、子会话、`plan` 和无交互客户端都会跳过。已有待审提案时先等待。排队输入优先，一个 daemon 同时最多执行一次自动改进。新前台任务会打断后台请求。切分支、撤销或重做、切换权限、最后一个支持提示的客户端离开也会丢弃旧任务。
- Pylon 使用当前会话模型做一次无工具调用，计入会话用量，禁用自动重试。输入包括压缩后的近期用户与助手文本、现有本地及全局条目和最近修订。对话快照最多 60 KiB，条目和修订上下文超过 60 KiB 会跳过并提示。没有充分证据时模型应返回 `{"edits":[]}`。
- 只接受本会话的结构化条目。任何无效编辑都会让整批提案失效。`full_access` 自动保存，`ask`、`auto_edit` 和 `auto` 都须逐条确认。保存前再次检查用户开关和权限。逐条写入过程中若发生文件错误，会报告已保存数量。历史面板中 `[auto · compact]` 表明提案来自自动改进，自动来源的条目仍可通过原有流程回滚。

## 作用域和存储

| 作用域 | 目录 | 可见范围 |
| --- | --- | --- |
| `local` | 会话工件目录下的 `harness/`，通常为 `PYLON_HOME/session-artifacts/<session_id>/harness/` | 当前会话，重启后重新附加仍可读。同项目的其他会话和子会话各自独立 |
| `global` | `PYLON_HOME/harness/` | 同一用户目录下所有项目和会话 |

两个目录分别保存 `harness_state.json` 和 `refinement_history.jsonl`。前者的 schema 为 1，按 `entries[kind][id]` 保存条目，`refinements` 保存事件。后者逐条记录变更前后值、原因和回滚来源。批准时再次检查条目内容和版本。其他条目的修改不影响本条审批。

内核启动时宿主设置 `PYLON_HOME`、`RLM_SESSION_ID`、`RLM_SESSION_DIR`、`RLM_HARNESS_STATE_DIR` 和 `RLM_GLOBAL_HARNESS_STATE_DIR`。宿主根据当前连接选择实际目录。修改 Python 环境变量不会改变目标，显式传入的 `state_dir` 必须与所选目录一致。用户目录 `config.json` 中的布尔值 `harnessRefinements` 优先，其次读取同目录 `settings.json`。设为 false 后关闭上述四类条目的读取、写入、模型摘要与审查。项目文件不能覆盖用户开关。

## Python 内核

`rlm.harness`、`harness`、`rlm.get_harness_state()` 和 `get_harness_state()` 指向同一个会话视图。读取时获取当前宿主状态。默认读取只查当前会话，缺项返回 None。要查共享记录，使用 `global_=True`、`**{"global": True}` 或带 `global:` 前缀的 ID。

```python
local = rlm.get_harness_state()
shared = get_harness_state(global_=True)
print(local.file_path, shared.file_path)
print(local.overview())
print(shared.search("测试约定", kind="memory", limit=3))
print(harness.get("subagent", "local:reader"))
print(harness.search_history("测试约定", role="user"))
```

下列操作直接申请写入。它们遵循当前会话的写权限，plan 模式会拒绝。用户要求先审查时应使用提案流程。示例使用新的 ID，重复创建会报错。

```python
entry = harness.create_memory("测试约定", "使用本地 registry fixture", id="test-registry")
assert local.entries["memory"][entry.id].version == 1
harness.update_memory(entry.id, entry.title, "只在回环地址启动 registry fixture")
harness.create_prompt_note("报告", "列出实际运行的测试和未覆盖的范围", id="reporting")
harness.create_skill("平方根", "调用标准库", id="sqrt",
    reference={"type": "python", "import": "math", "callable": "sqrt"},
    arguments={"x": "nonnegative number"})
harness.create_subagent("查阅者", "只读检查指定文件，给出证据位置", id="reader")
print(harness.snapshot()["entries"]["skill"]["sqrt"])
print(harness.plan_refinement("重复下载依赖", next_step="离线复测"))
```

通用方法有 `get`、`list`、`create`、`update`、`upsert` 和 `delete`。便利方法包括 `create_memory`、`update_skill`、`delete_prompt_note` 和相应的其他组合。删除缺失条目返回 False。实际验证后可调用 `harness.record_refinement("fixture", ["离线复测"], evidence="测试日志", outcome="通过")`。手动记录的事件可在 `local.refinements` 中查看，只有更改条目的操作才有可回滚的修订。

## 协议

| 请求 | 结果 |
| --- | --- |
| `workspace.select {path, refinement_notices?: bool}` | TUI 声明能展示后台费用提示与审查提案。默认 false，`questions: false` 也会禁用此能力。此标记不代替用户授权 |
| `refine.auto {enabled?: bool}` | 省略时查询，传入布尔值修改用户设置。返回 `system.notice`，后台提案沿用 `harness.refine_proposal` |
| `refine.run {global?: bool}` | `harness.refine_proposal {proposals: [...]}`，无会话材料时返回提示 |
| `refine.reject {id}` | 删除本会话的待审 ID，返回 `system.notice` |
| `refine.apply {id}` | 按宿主保存的提案执行，返回带应用目标的 `skills.state` |
| `refine.history {}` | `refine.revisions {revisions: [...]}`，包含作用域、修订 ID、是否已恢复和回滚来源。自动提案保存后标记 `automatic: true` |
| `refine.rollback {id, preview?: bool}` | 结构化修订传 true 先生成逆向提案。省略或 false 直接回滚并返回最新历史 |
| 内核 `harness.snapshot {scope}` | 当前目录、作用域、条目、事件和可选的 `factory_registry` 能力位。旧宿主缺少此字段时可显式查询 `harness.list("factory")` |
| 内核 `harness.edit` | `create` 和 `update` 返回条目，`delete` 返回布尔值，`record` 返回事件 |

模型的结构化输出示例

```json
{
  "summary": "保留本会话的测试约定",
  "rationale": "连续两次验证使用了相同的离线夹具",
  "expectedOutcome": "下一次验证不访问真实 registry",
  "edits": [
    {
      "kind": "memory", "action": "create", "id": "test-registry",
      "title": "测试约定", "content": "只使用回环地址上的 registry fixture",
      "reason": "避免把测试包发布到远端"
    }
  ]
}
```

同一批中对相同类型和 ID 的重复编辑以及无效引用会被明确丢弃并提示。客户端批准时传入其他路径和正文没有效力。旧模型返回的 `proposals` 文件提案仍可在默认模式下审查，目标由原有技能、提示词和记忆文件规则决定。其历史标记为 `file`，使用原来的 16 位十六进制 ID，回滚直接执行并校验目标文件。结构化条目不会写入这些文件。
