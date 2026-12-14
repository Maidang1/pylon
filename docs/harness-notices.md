# 会话中的 Harness 摘要和技能诊断

用 `/skills` 或 `pylon-agent skills --json` 检查技能来源、路径、可见性、解析错误和同名覆盖关系。用 `pylon-agent prompt --json` 查看所选会话当前的提示词和分段。预览不会启动 Python、导入包、发送模型请求或消耗首轮提示。

## 什么时候收到提示

| 情况 | 终端 | 模型 |
| --- | --- | --- |
| 新根会话第一次向模型提问时有无效的 SKILL.md 或同名冲突 | 一条黄色警告，列出名称、文件和原因。再次连接只回放原记录 | 不发送警告，正常展示获胜的可见技能 |
| 当前内核导入个人 Python 包失败 | 黄色的 Python skills unavailable，附技能名和实际异常 | 当前请求的动态指令含一段 `[python-skills-unavailable]`，每次请求至多一份 |
| 有已保存的本地或全局条目、Factory 定义或近期改进记录 | 通过提示词预览主动查看 | 一份 `[harness-digest]`，随状态和问题更新 |

两个警告沿用 `system.notice`。载荷中的 `custom_type` 分别为 `skill_problems` 和 `python_skills_unavailable`，后者的 `details.skills` 是失败的技能名数组。旧客户端仍可读取 `text`。内核警告只在本次导入状态变化时发出。重启后会根据新内核重新判断，不向新模型请求回放过时的导入错误。

## Python 包的执行边界

只把信任的个人包放进 `$PYLON_HOME/skills`。例如名为 `line-tools` 的技能须同时具备以下文件。

```text
skills/line-tools/SKILL.md
skills/line-tools/pyproject.toml
skills/line-tools/src/line_tools/__init__.py
```

**导入会执行包的顶层 Python 代码。** 在进入模型轮次时，宿主只向当前内核发送有效、未被覆盖、对模型可见的个人包。包文件解析后必须仍在个人目录内。工作区、插件、显式路径、Claude 兼容目录和 Factory CLI 驱动不会触发这种导入。手动技能和已关闭技能会跳过。仅有 `run.py` 的技能仍通过 `skills.run` 显式调用。不会安装依赖或生成 shell 命令。

内核协议用 `load_skills` 传递 `packages` 中的名称和入口绝对路径，用 `skills_result` 返回每个包的名称、模块名和异常。每个包在同一内核只导入一次，已占用的 SDK 名称会保留。加载成功后按技能文档调用模块，例如 `line_tools.count(...)`。加载失败的占位符会抛出带原始错误的 ImportError。修复依赖后重启内核再试。关闭可见性不会卸载已经导入的 Python 对象。直接使用 `!代码` 可绕过模型，首次模型轮次前不会自动准备这些模块。

## 摘要和用户开关

摘要按当前目标和最近四条用户或助手文本排序，多媒体消息只取文字。每种最多展示三项，每项正文最多 140 个字符，另列最近十条改进记录。子代理达到深度上限后不再推荐继续派生。Factory 仅展示所属根会话的定义概要，不带节点提示词和机器代码。完整条目可用 `harness.get("memory", "local:条目ID")` 或 `harness.search("关键词")` 检查。

用户可在 `$PYLON_HOME/settings.json` 设置 `"harnessRefinements": false`。同目录 `config.json` 的布尔值优先，项目设置无权覆盖。工具续轮、HTTP 重试、备用路由和预览会重新读取开关。关闭后隐藏动态摘要，已保存的数据、用户原文和普通技能诊断仍保留。独立的自动改进开关见 [审查和回滚](refine.md)。

对照 Prime `35ca7fa` 的 `session_engine/harness_digest.rs`、`refinement_gate.rs`、`skill_problems_notice.rs`、`skills_unavailable_notice.rs` 及 `pa-tui` 的自定义消息渲染。Pylon 把动态内容放在冻结前缀之外，空状态不追加摘要，不向日志或压缩摘要写入第二份模型上下文。导入 Prime JSONL 时保留可见的诊断和改进结果供回放，跳过外部会话的隐藏摘要与改进提示，不按正文标记删减用户消息。纯文本或 Markdown 中已丢失来源的内容仍按普通文本处理。
