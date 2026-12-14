import { Arrows, Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

const repo = "https://github.com/Maidang1/pylon/blob/main/"
function Evidence({ paths }: { paths: string[] }) {
  return <p>实现与用例见 {paths.map((path, i) => <span key={path}>{i > 0 && "、"}<a href={repo + path}><code>{path}</code></a></span>)}。</p>
}

export const sessions: Workflow = {
  slug: "sessions",
  title: "找回会话、切换分支和继续工作",
  summary: "恢复原会话、导入外部记录、分叉和原地切换各有不同的状态范围。这里从存储目录讲到图文恢复、排队输入、旁问和内核 shell，并列出原生 TUI 的实际操作键。",
  sections: [
    { title: "会话保存在哪里，恢复哪些状态", body: <>
      <Example>{`pylon-agent session list --json
pylon-agent session status SESSION_ID --json
pylon-agent --continue
pylon-agent --resume SESSION_ID
pylon-agent --session-dir ./history`}</Example>
      <p>默认 home 为 <code>~/.pylon</code>，在启动进程前设置 <code>PYLON_HOME</code> 可以改变。正常会话以 journal 保存历史，Python 内核按需启动。断开 TUI 后 daemon 仍可继续任务。<code>--continue</code> 或 <code>-c</code> 接最近会话，裸 <code>--resume</code> 打开会话浏览器，有 ID 时直接附加。<code>--no-session</code> 使用临时 daemon，正常退出清理临时状态，工作区文件的修改保留。</p>
      <table><thead><tr><th>默认路径</th><th>内容与恢复时机</th></tr></thead><tbody>
        <tr><td><code>$PYLON_HOME/sessions/ID.jsonl</code></td><td>根会话 journal，包含头部、turn、模型历史、事件和 parent_id。打开时重建当前路径。</td></tr>
        <tr><td><code>$PYLON_HOME/sessions/index.json</code></td><td>列表用的派生索引。缺失或损坏时按 journal 重建，列表本身不启动内核。</td></tr>
        <tr><td><code>session-artifacts/ID/</code></td><td>该会话产物根。子 journal 位于其父的 rlm/CHILD_ID.jsonl，子任务也有自己的产物目录。</td></tr>
        <tr><td><code>kernel-state.dill</code> / <code>kernel-state.json</code></td><td>产物目录中的最近变量快照及描述。下次内核启动时恢复，turn 结束后有新代码执行才安排快照。</td></tr>
        <tr><td><code>kernel/TURN_ID.dill</code> / <code>kernel/TURN_ID.json</code></td><td>回合前检查点，用于撤销/恢复。会话分支可能比保留的检查点更长。</td></tr>
        <tr><td><code>attachments/EVENT_SEQ.json</code></td><td>按原生日志事件顺序保存的图片 data URL，恢复图文时读取。</td></tr>
        <tr><td><code>queued-prompts.json</code> / <code>rpc-queue.json</code></td><td>分别保存 daemon 已接收与持久 Prime 控制器尚未发送的输入，重启后停放等待确认恢复。</td></tr>
        <tr><td><code>tree-labels.json</code> / <code>long-tasks.json</code></td><td>本地树标签与持久目标、调度记录。普通聊天导出只保留其中适用的数据。</td></tr>
      </tbody></table>
      <p>表中的 kernel、attachments 和状态文件路径均相对 <code>$PYLON_HOME/session-artifacts/ID/</code>。使用 <code>--session-dir DIR</code> 时，根日志和 index.json 直接放在 DIR，产物位于 DIR/session-artifacts，socket 为 DIR/pylond.sock，用户模型配置仍来自 PYLON_HOME。该参数在启动时选存储，不能与 --no-session 混用。</p>
      <p><code>Session.open</code> 读日志头和元数据，根会话先处理未完成的 restore，再重建上下文。<code>PtcBridge</code> 在用户代码执行前恢复最新快照。缺 dill 会明确提示快照与变量恢复被禁用。快照无效、变量无法序列化或晚于最后快照的状态丢失也会报告，恢复聊天记录不保证恢复所有 Python 对象。普通外部文件导入和 fork 使用新内核。</p>
      <Evidence paths={["zig/engine/session/store.zig", "zig/engine/session/session.zig", "zig/engine/session/journal.zig", "zig/engine/kernel/bridge.zig", "zig/clients/cli/launch.zig", "docs/session-import.md", "tests/session_recovery.test.ts", "tests/session_management.test.ts"]} />
    </> },
    { title: "查找、旁观、命名和归档", body: <>
      <Example>{`pylon-agent list --json
pylon-agent list --all --json
pylon-agent session list --archived
pylon-agent rename "代码检查" "待合并检查"
pylon-agent attach "待合并检查"
pylon-agent stop "待合并检查" --json

/sessions
/sessions archived
/rename 待合并检查`}</Example>
      <p><code>list</code> 默认列当前工作区活跃根，<code>--all</code> 加入本机 daemon 各工作区的已保存根。<code>session list</code> 默认包含当前工作区已保存根，<code>--archived</code> 单独选归档列表。JSON 行可用 source、loaded、status 区分 active/running/idle 与 saved/inactive。已有持久任务可能在 daemon 启动后就处于活跃状态。</p>
      <p>名字按大小写精确匹配优先。活跃 ID 可用忽略大小写和连字符的唯一后缀，已保存 ID 可用唯一前缀，歧义会在操作前失败。完整 ID 最明确。<code>latest</code> 保留特殊含义。bare status 是宿主服务状态，最近会话用 session status。</p>
      <table><thead><tr><th>浏览器默认键</th><th>实际动作</th></tr></thead><tbody>
        <tr><td>空提示按 ←，或 /sessions</td><td>打开浏览器，保留当前聊天附件。输入文字搜索标题、首问、ID 和工作区。</td></tr>
        <tr><td>↑/↓、PgUp/PgDn、Home/End</td><td>移动选择。Enter/→ 打开根会话或展开子任务摘要，Alt+→ 只折叠/展开所选父节点。</td></tr>
        <tr><td>Ctrl+G</td><td>保留查询并切换消息全文搜索。扫描本地 journal 的用户消息和已完成回答，包含其他分支。</td></tr>
        <tr><td>Ctrl+W</td><td>只读旁观，不附加。向上滚动暂停跟随，End 回到底部继续跟随。</td></tr>
        <tr><td>Space</td><td>给所选会话写 follow-up，Enter 发送，Esc 取消。正在输入查询时 Space 是空格。</td></tr>
        <tr><td>Ctrl+O / Ctrl+F</td><td>查看派发子任务的 Python 记录，或筛选所属根的 Factory 运行，再次 Ctrl+F 看工作区运行。</td></tr>
        <tr><td>Ctrl+R / Ctrl+N</td><td>重命名根，或新建聊天。</td></tr>
        <tr><td>Ctrl+X / Ctrl+A</td><td>请求归档根，仅 y 确认。归档可恢复，不会停止任务或永久删除日志。</td></tr>
        <tr><td>Ctrl+L / ← / Esc</td><td>切换活跃与归档列表。归档列表 Ctrl+A 还原。← 返回父级/折叠/退出，Esc 先清搜索再关闭。</td></tr>
      </tbody></table>
      <p>搜索和旁观不加载已保存会话。回复根走 inbox，回复子任务由原始父调度器处理，给已保存子任务发消息时才恢复所属关系。queued 回执表示已排入投递，失败或 killed 子任务拒绝续问。<code>stop</code> 会中断当前工作并清除待处理输入与唤醒，同时保留 journal。永久删除属于 Prime <code>delete_saved_session</code>，只接受当前存储中未加载根的精确绝对日志路径。</p>
      <Evidence paths={["zig/clients/tui/session_browser.zig", "zig/clients/tui/session_actions.zig", "zig/clients/tui/session_content.zig", "zig/engine/session/selectors.zig", "docs/session-browser.md", "docs/session-management.md", "tests/agents_browser.test.ts", "tests/session_management.test.ts"]} />
    </> },
    { title: "恢复外部文件与导入副本", body: <>
      <Example>{`pylon-agent --resume './saved chat.jsonl'
pylon-agent --cwd . --resume './saved chat.jsonl' -p "继续检查"
pylon-agent --fork './saved chat.jsonl'
pylon-agent session import './saved chat.jsonl'

/resume 'saved chat.jsonl'
/import 'saved chat.jsonl'`}</Example>
      <p>可读 Prime JSONL v1/v2/v3、Pylon 原始 journal、Pylon v1/v2 archive，以及 .md/.markdown 对话。路径有斜杠或上述扩展名时按文件解释，Prime 会话须给文件路径。CLI 普通文件 resume 默认跟随原日志 cwd/workspace，原目录不存在会报错，可用显式 <code>--cwd</code> 改目的地。fork、import 与 TUI 文件操作使用选定工作区。</p>
      <table><thead><tr><th>操作</th><th>身份、默认值与作用</th></tr></thead><tbody>
        <tr><td>resume 本 home 原始根日志</td><td>识别其真实路径后按原 ID 重开，使用已有本地会话状态。</td></tr>
        <tr><td>resume 外部文件</td><td>首次按规范文件路径和工作区路径生成 import- 前缀受管副本。再次 resume 接回该副本，继续此前新回合。</td></tr>
        <tr><td>session import / /import</td><td>默认创建独立副本，CLI 打印新 ID，TUI 直接附加。默认只读源文件最后条目的 parent 链。</td></tr>
        <tr><td>--fork ID|PATH</td><td>在当前工作区创建新会话，源日志保持不变。文件 fork 不支持本地 --turn 选择。</td></tr>
      </tbody></table>
      <p>resume 副本不会跟随源文件之后的修改，源文件仍需可访问以确定 canonical path。再次读取源的新内容应 import 或 fork。原文件 ID 不覆盖无关本地会话。<code>session_file.readBranch</code> 解析来源，<code>actions.importFile</code> 选择重开或新副本，<code>archive.openAs</code> 原子创建本地日志。缺 parent、重复 ID、不支持的版本都会失败，创建过程不会执行导入的工具。</p>
      <p>Prime 导入把工具调用、输出与 shell 活动变成可读文字，图片和视频变为占位。provider 状态、隐藏 thinking、Python 变量、工作区文件、undo 检查点与运行进程不迁移。Pylon archive 保留其支持的模型 item 和工具记录，但外部导入同样不能解析另一个会话的私有图片附件目录。下一次提问才会把导入上下文发给当前模型。</p>
      <Evidence paths={["zig/clients/cli/session_files.zig", "zig/engine/session/session_file.zig", "zig/engine/session/actions.zig", "zig/engine/session/archive.zig", "docs/session-import.md", "tests/session_import.test.ts", "tests/session_actions.test.ts"]} />
    </> },
    { title: "预览、选择或保留全部 Prime 分支", body: <>
      <Example>{`pylon-agent session import ./chat.jsonl --list-branches --json
pylon-agent session import ./chat.jsonl --branch SOURCE_ENTRY_ID
pylon-agent session import ./chat.jsonl --all-branches

/import --list-branches 'chat.jsonl'
/import --branch SOURCE_ENTRY_ID 'chat.jsonl'
/import --all-branches 'chat.jsonl'`}</Example>
      <p>分支参数只用于 Prime v2/v3，默认关闭。<code>--list-branches</code> 在 CLI 本地读取，不启动 daemon、不建会话、不调用模型。JSON branches 每项含 id、active、preview、labels，星号表示默认路径。TUI 用 ↑/↓、Enter 选择一条路径导入，Esc 退出。<code>--branch</code> 可选列出的 tip 或任一确切源 entry ID。all-branches、branch、list-branches 互斥，也不能把选分支和 resume 混用。</p>
      <Example>{`{"type":"session.import","payload":{"path":"chat.jsonl","all_branches":true}}
{"type":"session.tree","payload":{}}

# Prime worker 的等价入口
{"id":"import","type":"import_jsonl","inputPath":"chat.jsonl","allBranches":true}
{"id":"tree","type":"get_session_tree"}`}</Example>
      <p>全部导入将树保存在一个新根中，当前路径仍由源文件最后一条记录的 parent 链确定。末尾 label 指向别的分支不会擅自改变路径。已完成公共回合共享，若同一回合内部有多个回答分叉，导入器会分别复制该回合的用户输入和公共输出，让每个答案都有独立切换目标。没有用户问题的路径用 <code>Prime · ID</code> 标记，能切换但没有草稿可编辑。compaction 的 retained 引用只取该分支祖先。</p>
      <p>导入器先验证所有分支。无可映射对话报 <code>UnmappablePrimeBranch</code>，不同源 tip 省略字段后无法区分报 <code>IndistinguishablePrimeBranches</code>，压缩引用无效报 <code>InvalidCompaction</code>。失败保留源文件，可改为单路径导入。源 label 的最后一次赋值有效，空标签清除。可映射标签写入本地节点，时间为导入时间。只属于设置等不可映射行的标签留在源与预览中。</p>
      <p>恢复后用 /tree 查看，Ctrl+D 显示助手回答。<strong>切换必须使用新本地 ID</strong>。原生 session.tree 用 turn_id，Prime navigate_tree 用 get_session_tree 的 entry.id，分页显示 ID 又是另一种标识。原生导出和 Prime export_jsonl 都只输出当前路径，不能作为保留全部分支的备份。</p>
      <Evidence paths={["zig/engine/session/session_file.zig", "zig/engine/session/archive.zig", "zig/clients/rpc/tree_rpc.zig", "docs/session-import.md", "tests/session_import.test.ts", "tests/prime_branches.test.ts", "tests/tree_rpc.test.ts"]} />
    </> },
    { title: "选择对话起点与工作目录", body: <>
      <Example>{`/tree
/tree --switch 12
/tree --edit 12
/tree 12
/fork --turn 12 尝试另一种修复
/clone

# 需要独立文件目录时，从 shell 启动
pylon-agent --worktree review`}</Example>
      <table><thead><tr><th>命令</th><th>目的与状态范围</th></tr></thead><tbody>
        <tr><td><code>/tree --switch 12</code></td><td>在当前 session ID 中接到第 12 回合回答之后，所有附件看到新路径。Python 命名空间与工作区仍是实时状态。</td></tr>
        <tr><td><code>/tree --edit 12</code></td><td>同会话移到输入前，把原始问题载入空编辑器，不提交。不覆盖已有草稿，不恢复附件。</td></tr>
        <tr><td><code>/tree 12</code></td><td>复制到第 12 回合回答之后，创建独立新会话和新内核。</td></tr>
        <tr><td><code>/fork --turn 12</code></td><td>复制到该回合输入前，从那里尝试新解法。</td></tr>
        <tr><td><code>/clone</code> / <code>/fork</code></td><td>复制当前对话路径，源会话仍保留。</td></tr>
        <tr><td><code>--worktree NAME</code></td><td>在独立 Git 检出目录工作。首次从当前 HEAD 创建 pylon/NAME 分支，再次同名启动重开该 worktree。</td></tr>
      </tbody></table>
      <p>复制与导航默认不调用模型。树操作要求持久根空闲，原地切换前还需停止运行中子任务。实际切换追加指向目标祖先的 developer item，重建上下文并向模型说明内核和文件未倒回。原会话的设置、用量、调度继续保留。实际移动会结束旧 redo 链，重复选择当前回合保持原状。需要恢复变量或文件时使用 /undo、/rewind 的检查点流程。</p>
      <p><code>core/worktree.open</code> 对 Git common directory 的真实路径做 SHA-256，取前 16 位，目录位于 <code>$PYLON_HOME/worktrees/HASH/NAME</code>。名称只能用字母、数字、连字符和下划线，首字符须字母或数字。它检查 git worktree list 后才创建，Git 冲突和失败直接返回诊断。该入口隔离文件，是否恢复旧对话由额外会话选择决定。</p>
      <p>/undo 默认撤销最近回合并恢复有记录的 agent 文件写入，/redo 恢复撤销链。/rewind 中按 f 在 recorded、off、all 三种文件范围间切换，Enter 执行，Esc 退出。all 包括该回合内未归属 agent 的文件改动。文件在回合后又被改动时，冲突检测会先报 WorkspaceEditConflict。检查点默认保留最近 20 个内核回合和 50 个文件回合，并考虑其他分支与 redo 目标。缺失或已裁剪的快照会在恢复结果中说明，不重跑旧工具来补状态。</p>
      <Evidence paths={["zig/engine/session/tree.zig", "zig/engine/session/actions.zig", "zig/engine/session/rewind.zig", "zig/clients/tui/panel_ui.zig", "zig/daemon/dispatch_sessions.zig", "zig/core/worktree.zig", "docs/branch-switching.md", "tests/branch_switching.test.ts", "tests/rewind_workspace.test.ts", "tests/workspace-tools.test.ts"]} />
    </> },
    { title: "同一条 turn 记录怎样切出前后两个位置", body: <>
      <p><code>tree.Point</code> 有 current、before、after。turn 记录是用户输入前的检查点。下图中 12 是目标回合入口，13 和 14 是这一轮，15 是指回 11 的 undo。即使当前在 15，by_id 仍能找到已离开的 12。</p>
      <Figure n={1} width={720} height={270} label="第 11 条记录有两个后代路径，12 通向旧回答，15 通向撤销后的分支" caption="before(12) 取 parent 11，after(12) 取最后一个连续后代 14。数字是示例日志 ID，请使用 /tree 返回的实际 turn ID。">
        <Arrows id="session-cut" />
        <Box x={16} y={102} width={148} name="11 · 上轮回答" detail="before(12)" active />
        <Box x={234} y={26} width={140} name="12 · turn" detail="用户输入前的标记" />
        <Box x={419} y={26} width={114} name="13 · item" detail="本轮问题" />
        <Box x={562} y={26} width={142} name="14 · item" detail="本轮回答 · after" active />
        <Box x={234} y={181} width={140} name="15 · undo" detail="parent_id = 11" />
        <path d="M164 133 H197 V57 H232 M374 57 H417 M533 57 H560" className="d-line" />
        <path d="M197 133 V212 H231" className="d-line-muted" markerEnd="url(#session-cut-muted)" />
      </Figure>
      <p><code>leafAt</code> 先确认目标是 turn。before 返回 parent，after 向后扫描连续后代，到以下边界停止。</p>
      <Example>{`if (node.parent != last or node.kind == .turn or node.kind == .undo or node.kind == .redo) break;
last = node.id;`}</Example>
      <p><code>archive.captureFork</code> 经 pathSetFrom 和 forEachIn 只采集选中路径。<code>openCopy</code> 分配新的 sess- ID，<code>openAs</code> 以文档 sequence_high_water 和 span 引用确定起始序号，再逐条编号，避免与复制的 span ID 冲突。工具事件 id/exec_id 加新会话前缀并移除 vars，防止新内核变量面板显示旧变量。本地 fork 另按目标事件号复制所选图片附件，源会话随后不可访问也可回放。</p>
      <p>新副本的 Python 变量与文件检查点不随对话复制，文件使用所选工作区当前内容。会话原地导航则继续使用现有内核。tests/session_tree.test.ts 在离开旧分支后改 sentinel 文件，再做 before/after，分别检查目标回答、原 journal 字节和文件内容。跨分支切换与导入树由另两组用例覆盖。</p>
      <Evidence paths={["zig/engine/session/tree.zig", "zig/engine/session/archive.zig", "zig/engine/session/image_replay.zig", "tests/session_tree.test.ts", "tests/branch_switching.test.ts", "tests/prime_branches.test.ts"]} />
    </> },
    { title: "树浏览器、标签和可选分支摘要", body: <>
      <table><thead><tr><th>默认键</th><th>动作</th></tr></thead><tbody>
        <tr><td>↑/↓、Home/End、PgUp/PgDn</td><td>选择和翻页。输入文字搜索预览、类型与标签，空格分词，ASCII 忽略大小写。</td></tr>
        <tr><td>Enter / e / c</td><td>在当前会话切换到回答后 / 回到输入前编辑 / 独立复制至回答后。e/c/s 为保留快捷键，搜索这些开头的词先输入 /。</td></tr>
        <tr><td>s</td><td>为下一次切换、编辑或复制开启摘要。初始关闭。</td></tr>
        <tr><td>Shift+L / Shift+T</td><td>编辑标签 / 切换显示标签的 UTC 修改时间。Enter 保存，空值清除，Esc 放弃。</td></tr>
        <tr><td>Ctrl+← 或 Alt+← / Ctrl+→ 或 Alt+→</td><td>折叠或到分支起点 / 展开或沿分支到下一分叉。</td></tr>
        <tr><td>Ctrl+D / Ctrl+T / Ctrl+U / Ctrl+L / Ctrl+A</td><td>默认视图 / 隐藏工具 / 仅用户 / 仅标签 / 全部可浏览条目。</td></tr>
        <tr><td>Ctrl+O / Ctrl+Shift+O</td><td>向前/向后循环过滤器。Esc 先清搜索，再关闭。</td></tr>
      </tbody></table>
      <p>打开 picker 时依次读用户 <code>$PYLON_HOME/settings.json</code> 和项目 <code>.pylon/settings.json</code>。treeFilterMode 默认 user-only，支持 default/no-tools/user-only/labeled-only/all。branchSummary.skipPrompt 默认 false，普通 Enter 会先提供 No summary、Summarize、Summarize with custom prompt，初始选 No summary。设置 true 跳过该选择，仍不会默认开启摘要。</p>
      <Example>{`{
  "treeFilterMode": "all",
  "branchSummary": { "skipPrompt": true }
}

/tree --switch 12 --summarize
/tree --edit 12 --summarize 重点保留失败测试
/fork --turn 12 --summarize
/tree --abort`}</Example>
      <p>标签存 <code>tree-labels.json</code>，不进模型历史和普通导出，也不随本地 fork 复制。标签请求需单行文字和有效 entry ID，不能与导航混发。其他客户端重开树后看到更新。</p>
      <p>摘要明确开启后可能产生一次模型调用。daemon 沿离开分支的 parent 链找到共同祖先，只总结被离开的部分，工具关闭并禁用重试。可用 auxiliaryModel 时选辅助模型，否则用会话模型。没有可总结内容直接移动。失败、取消或空回答保留原会话选择。--replace 需配非空自定义指令才能替换默认摘要结构，offline 禁止该模型调用。摘要只记录有证据的文件操作，不扫描文件来推断改动。</p>
      <Evidence paths={["zig/clients/tui/tree_browser.zig", "zig/clients/tui/tree_list.zig", "zig/engine/session/tree_entries.zig", "zig/daemon/branch_summary.zig", "zig/engine/agent/branch_summary.zig", "docs/tree-browser.md", "docs/branch-switching.md", "tests/tree_browser.test.ts", "tests/branch_summary.test.ts"]} />
    </> },
    { title: "图片为什么能在本地恢复，何时会缺失", body: <>
      <Example>{`pylon-agent rpc --prime --daemon --session SESSION_ID
{"id":"preview","type":"attach","capabilities":["elide_snapshot_images"]}
{"id":"full","type":"get_messages","page":{"from":"end","limit":20}}

# 原生客户端在 attach 之前选择需要图片的回放
{"type":"workspace.select","payload":{"path":"/absolute/project","tool_images":true}}
{"type":"session.attach","payload":{"session_id":"SESSION_ID"}}`}</Example>
      <p>持久会话把有序图片 data URL 写到产物目录的 <code>attachments/EVENT_SEQ.json</code>，权限仅所有者可读写。user.message 和 ptc.exec_end 保留图片数量，文件名使用原生日志数字 ID，恢复不重跑 Python cell、不重读原始图片路径。重复图片也保持次数和顺序。</p>
      <p>原生连接默认不读私有附件，<code>workspace.select.tool_images</code> 默认 false，连接在 attach 前设 true 才取得回放 payload.images。Prime 适配器自动启用，实时 Python 图片仍走 ptc.images。elide_snapshot_images 默认关闭，开启只清空工具图片 data 并给出 elidedBytes，用户图片不省略。能从前 1 KiB 文件头解析时附 widthPx/heightPx，读取不到就省略尺寸。后续不带该 capability 的 get_messages 仍可取全图。</p>
      <p>图片数量存在但附件缺失或无效时显示 <code>[1 saved image unavailable]</code> 等占位，原文字保留。旧事件没有数量时保持纯文本。外部导入和可移植 archive 无法找到原会话私有附件，临时会话不保存附件，原生视频不走此恢复路径，抽帧图片可以。应连同 journal 保留本地 artifacts。本地 fork 已复制所选附件，不依赖源的图片目录。</p>
      <Evidence paths={["zig/engine/session/image_replay.zig", "zig/engine/session/archive.zig", "zig/clients/rpc/messages.zig", "zig/clients/rpc/transcript.zig", "zig/clients/rpc/image_dimensions.zig", "docs/rpc-image-replay.md", "tests/rpc_image_replay.test.ts"]} />
    </> },
    { title: "steer 与 follow-up 决定消息何时交给模型", body: <>
      <Example>{`/steer 先查序列化
/queue 再检查导入
/queue
/queue --clear
/queue --resume

pylon-agent send SESSION_ID --follow-up "检查测试结果"`}</Example>
      <p>主提示 Enter 或 /steer 在下一次完整模型步骤边界交付，Alt+Enter 或 /queue 等空闲开后续回合。空闲时二者都可立即开始。单独 Python 执行或 compaction 没有模型边界，steer 此时留到下一轮。工具调用与返回值配对完成后才插入用户消息。队列的前导 ! 保持文字，不能借排队触发直接命令。</p>
      <Sequence id="steer-boundary" n={2} lanes={["终端", "Session.steering", "当前回合"]} steps={[
        [0,1,"/steer 先检查输出"], [0,1,"/queue 再检查导入"],[2,1,"工具结果已配对，inject()"],[1,2,"取出 steer，追加 user item"],
        [2,1,"本轮结束，finish()"],[1,2,"未暂停的后续提示接手"],
      ]} caption="队列接收与安全注入分别处理。回合线程只在完整工具步骤后写入 steer，结束时把 busy 槽位直接移交给后续输入，队列无可运行项才发布 idle。" />
      <p><code>steering.receive</code> 经 admit 尝试占空闲槽位，否则在会话锁内加入输入，是否能进本轮取决于 accepts_steer 与 suspended。<code>takeSteer</code> 在同一锁内消费 eligible 输入或关闭最后边界。<code>finish</code> 将剩余可运行输入转为后续轮次，暂停的人工输入继续停放，inbox 唤醒独立保留。人工输入在同源同队列内有顺序，优先于后台通知。</p>
      <table><thead><tr><th>主提示默认键或命令</th><th>用途和边界</th></tr></thead><tbody>
        <tr><td>Alt+↑ / Alt+↓</td><td>从最新待发消息开始浏览，或回到原草稿。</td></tr>
        <tr><td>Ctrl+Alt+↑ / Ctrl+Alt+↓</td><td>在所选队列内交换位置。</td></tr>
        <tr><td>编辑后 Enter / Alt+Enter</td><td>替换并作为 steer / follow-up 提交。清空文字且无新图时撤回该条。</td></tr>
        <tr><td>Esc</td><td>离开队列编辑并还原原草稿。</td></tr>
        <tr><td>/queue --clear / /queue --abort</td><td>撤回待发用户输入 / 同时中断本轮，保留 inbox 唤醒。</td></tr>
        <tr><td>/queue --resume</td><td>显式恢复重启后停放的队列。</td></tr>
      </tbody></table>
      <p>编辑请求包含 lane、队列内零基 index 和精确 expectedText。另一客户端已改动或投递时返回 rejected，当前草稿保留。编辑图片说明默认保留旧图，新增附件替换旧图。原生视频不能排队，草稿留在编辑器，抽帧图片可排队。保存根将人工输入写 queued-prompts.json，重启打开后 suspended，消费前从检查点移除。崩溃可能中断已取出的那一轮，应先看 transcript 再重试。</p>
      <Example>{`{"type":"prompt.queue_mutate","payload":{"lane":"followUp","index":0,"expectedText":"检查测试结果","mutation":{"type":"replace","text":"先检查失败用例","lane":"steering"}}}
{"type":"prompt.queue_resume","payload":{}}`}</Example>
      <p>Prime 的 set_steering_mode/set_follow_up_mode 默认 one-at-a-time，可改 all，仅属于该控制器。持久 Prime 未发输入还会保存 rpc-queue.json，完整恢复流程见<a href="#tech/workflows/clients">协议客户端工作流</a>。<code>stop ID</code> 比清用户队列范围更大，还清待处理唤醒并中断工作。</p>
      <Evidence paths={["zig/engine/agent/steering.zig", "zig/engine/session/steering_queue.zig", "zig/clients/tui/state/queued.zig", "zig/clients/rpc/queue.zig", "docs/queued-messages.md", "tests/queued_messages.test.ts", "tests/session_management.test.ts"]} />
    </> },
    { title: "旁问与私有 Bash 的上下文边界", body: <>
      <Example>{`/btw 为什么选这个文件
/side 这次变更会影响哪些调用方

# 已打开旁问面板后，可以直接追问或执行
!git status --short
!!git diff --stat

/btw cancel
/btw clear`}</Example>
      <p>/btw 和 /side 在当前连接上发起独立、无工具的模型问题，主回合继续执行。每次复制当时主历史与有效系统提示，再加本连接成功的旁问问答。尚未配对的工具记录转成引用文本。模型使用当前会话配置及重试设置，回答不计入主 journal 或主会话用量汇总，模型提供方仍收到这些内容并可能计费。</p>
      <p><code>consult.Chat.start</code> 管理一条连接的活动请求，<code>Run.complete</code> 以 with_tools=false 请求模型。consult.delta 流式显示，consult.retry 清预览，consult.answer 替换最终答案。取消、工具请求、截断或空答案不进入后续上下文。切会话、断线、clear 会丢弃这段内存历史，没有持久化选项。</p>
      <table><thead><tr><th>旁问默认键</th><th>实际动作</th></tr></thead><tbody>
        <tr><td>Enter / Alt+Enter</td><td>发送旁问或追问，绝不进入主队列。仍有私有请求运行时保留草稿。</td></tr>
        <tr><td>Shift+Enter / Ctrl+J</td><td>换行。↑/↓ 在草稿边缘浏览旁问自身历史。</td></tr>
        <tr><td>PgUp/PgDn、滚轮 / Ctrl+O</td><td>滚动 / 展开私有面板和已保留 Bash 输出，不改变主 transcript 详情设置。</td></tr>
        <tr><td>Ctrl+C</td><td>取消当前旁问、私有 Bash 或其审批，空闲时清私有草稿，主任务继续。</td></tr>
        <tr><td>Esc / /btw clear</td><td>取消并关闭面板、忘记历史。若有选择文本，第一次 Esc 先去掉选择。</td></tr>
        <tr><td>审批中 Ctrl+B</td><td>打开旁问编辑器。关闭后回到原审批，保留选择与拒绝反馈。</td></tr>
      </tbody></table>
      <p>打开面板后，<code>!COMMAND</code> 用 /bin/bash -c 在会话工作区执行，成功完成的结果进入后续旁问上下文。<code>!!COMMAND</code> 只展示，不给旁问模型。首次 <code>/btw !example</code> 仍是文字问题。两者都遵循会话权限、沙箱与 PreToolUse hooks，不能由模型答案触发执行。</p>
      <p>plan 要求只读沙箱，ask 需私有 y/n 确认，auto_edit/auto 在沙箱可用时执行、无沙箱时仍需私有确认，full_access 直接运行。Enter 或粘贴不能代替 y 许可。命令超时固定 120 秒，预览与最终尾部至多 50 KiB，最终至多 2,000 行，没有全量输出文件。取消、拒绝、启动失败或超时不加入旁问上下文。</p>
      <Example>{`{"type":"consult.ask","payload":{"text":"解释当前待审操作"}}
{"type":"consult.bash","payload":{"command":"pwd","exclude_from_context":true}}
{"type":"consult.cancel","payload":{}}`}</Example>
      <p>原生请求私有回复 seq=0，只回发起连接。exclude_from_context 默认 false。consult.ask 可带 previous_turns 数组，显式空数组只为此次问题覆盖历史。Prime start_side_question 用 sideQuestionId、question、previousTurns 和可选 clientId，省略 previousTurns 会传空列表，客户端需自己带成功历史。</p>
      <Evidence paths={["zig/clients/tui/side_questions.zig", "zig/engine/agent/consult.zig", "zig/engine/agent/consult_bash.zig", "zig/clients/rpc/side_question.zig", "docs/side-questions.md", "tests/side_questions.test.ts", "tests/side_terminal.test.ts"]} />
    </> },
    { title: "内核 shell 的启动、观察与停止", body: <>
      <p>PTC Python cell 内预载的 rlm 可启动非交互 Bash，stdin 关闭，stdout/stderr 合并。默认 persistent=False，每条命令独立进程，shell 变量和 cwd 不跨命令继承。启动仍经过 sh.start 的权限和 hook 检查，工作目录必须在 workspace 内。</p>
      <Example>{`job = rlm.bash("python -m unittest discover")
print(job.pid, job.running)
print(job.tail(10))
result = await job
print(result.output)

# 保存根会话中的 POSIX 后台命令可显式持久化
job = rlm.bash("python -m unittest discover", persistent=True)
# 后续内核恢复存活任务
for saved in rlm.persistent_shells():
    print(saved.pid, saved.running, saved.tail(8))`}</Example>
      <p>非零退出码是结果，权限或启动失败抛异常。saved root 中慢命令的 await 默认最多等 30 秒，有较多其他工作时缩短为 10/4/2/1 秒并返回 BashSnapshot，命令继续运行。在内核环境设置正数 <code>PYLON_BASH_AWAIT_TIMEOUT_MS</code>，兼容 PRIME_AGENT_BASH_AWAIT_TIMEOUT_MS，可覆盖等待窗口，下一次等待读取。该值只控制等待窗口，命令可继续运行。子 agent、Factory driver 和临时 daemon 的 await 等到完成。</p>
      <p>普通 job.output()/tail() 读缓冲不消费结果。跨 cell 完成会发一次 bash-done inbox 通知，读取最终 result 或 poll 会消费结果并撤回未读通知。persistent=True 将记录、日志和退出状态保存在会话 bash 产物目录，正常内核或 daemon 停止后进程可继续，下一次 persistent_shells()/bash 恢复。live handle 不写进 dill，旧 activity ID 也不能当成重启后的身份。</p>
      <Example>{`/shells

# 已附加的 Prime 控制器每行发送
{"id":"list","type":"list_kernel_bash"}
{"id":"tail","type":"tail_kernel_bash","activityId":"使用 list 返回的 id","lines":50}
{"id":"stop","type":"kill_kernel_bash","activityId":"使用 list 返回的 id"}`}</Example>
      <table><thead><tr><th>/shells 默认键</th><th>动作</th></tr></thead><tbody>
        <tr><td>↑/↓ / r</td><td>选择进程组 / 刷新列表，也可在 /tasks 按 b 打开。</td></tr>
        <tr><td>Enter / m</td><td>读取尾部 50 / 200 行，PgUp/PgDn 滚动。</td></tr>
        <tr><td>k 然后 y</td><td>请求停止所选 running 进程组，Esc 取消确认或关闭面板。</td></tr>
      </tbody></table>
      <p>tail.lines 默认 50，范围 1–200，列表保留全部 live 与最近 64 个完成 handle，序列化最多 16 KiB。activityId 是不透明句柄，PID 仅展示。前台命令退出时后台子进程可能仍在，应以 status=running 判断是否可停止。killed=true 只确认停止请求，再读 finished 确认完成。原生 <code>kernel.bash</code> 直接发到已运行内核的 RPC reader，不启动新内核或执行 Python 来控制。内核不可用、未知 ID、三秒等待过期会报错。rlm.bash、交互 sh.start、旁问 Bash 与调度任务有各自生命周期。</p>
      <Evidence paths={["python/ptc_worker/sdk/bash.py", "python/ptc_worker/sdk/bash_process.py", "zig/clients/rpc/kernel_bash.zig", "zig/clients/tui/shell_ui.zig", "zig/engine/kernel/bridge.zig", "docs/shell-sdk.md", "docs/kernel-bash-rpc.md", "tests/shell_sdk.test.ts", "tests/kernel_bash_rpc.test.ts", "tests/kernel_shells_tui.test.ts"]} />
    </> },
    { title: "导出、复制与分享的保留范围", body: <>
      <Example>{`/copy
/copy all
/export
/export review.md
/export review.jsonl

pylon-agent session export SESSION_ID ./review.html
pylon-agent session export './saved chat.jsonl' ./portable.jsonl

# 需要主动发布时，在 TUI 执行
/share gist`}</Example>
      <p>/copy 默认最近回答，all 复制可读对话。/export 默认在会话工作区创建 ID.html，.md/.markdown 输出可读文本，.jsonl 输出 Pylon v2 archive。session export FILE 可离线转文件，无需 daemon 或模型，默认文件名为 pylon-session-源文件名.html。按 ID 导出由 daemon 处理，已有目标拒绝覆盖。</p>
      <p>原生导出由 <code>archive.capture</code> 取当前路径，然后写 HTML、Markdown 或 archive。普通 archive 保留支持的模型记录和工具事件，但不打包全部分支、实时内核、workspace 或私有附件。离线导出 Prime 文件默认同样只读最后 entry 的 parent 链。Prime <code>export_jsonl</code> 使用适配器显示历史输出线性 v3 消息，包含当前压缩摘要，与原生 Pylon archive 格式不同。</p>
      <p>/share gist 在取得 Markdown 后调用本机 <code>gh gist create --filename ID.md -</code>。需已安装并登录 gh，上传动作由用户显式触发，返回地址持有者可阅读。分享失败显示实际 gh 诊断。日志可能含提示、代码与工具结果，导出范围取决于当前分支，没有自动脱敏配置。</p>
      <Evidence paths={["zig/engine/session/actions.zig", "zig/engine/session/archive.zig", "zig/engine/session/session_file.zig", "zig/clients/rpc/prime.zig", "zig/clients/tui/workspace.zig", "docs/session-import.md", "tests/session_actions.test.ts", "tests/session_import.test.ts"]} />
    </> },
    { title: "主提示键位、草稿暂存与配置生效", body: <>
      <table><thead><tr><th>主提示默认键</th><th>动作</th></tr></thead><tbody>
        <tr><td>Enter / Alt+Enter</td><td>提交或 steer / 后续消息。Shift+Enter、Ctrl+J 换行。</td></tr>
        <tr><td>Esc / Ctrl+C / Ctrl+Z</td><td>主提示 Esc 中断，Ctrl+C 断开 TUI，Ctrl+Z 挂起终端。面板与审批有自己的优先键位。</td></tr>
        <tr><td>Ctrl+B / Ctrl+O / Ctrl+T</td><td>后台任务 / Python 步骤详情 / 思考内容。</td></tr>
        <tr><td>Shift+Tab / Ctrl+V</td><td>切换权限模式 / 粘贴图片。</td></tr>
        <tr><td>Ctrl+P / Ctrl+N</td><td>上一条/下一条输入历史。</td></tr>
        <tr><td>Ctrl+L / Alt+M / Shift+Alt+M</td><td>打开模型选择器 / 下一个模型 / 上一个模型。Ctrl+L 在会话浏览器中另用于归档列表。</td></tr>
        <tr><td>Ctrl+S / Ctrl+G</td><td>暂存或恢复草稿 / 外部编辑器。</td></tr>
        <tr><td>空提示 ? / /hotkeys / /help</td><td>查看当前有效快捷键，Esc 关闭。</td></tr>
      </tbody></table>
      <p>用户键位来自 <code>$PYLON_HOME/keybindings.json</code>，项目 <code>.pylon/keybindings.json</code> 覆盖相同行为。默认无需文件，每项可为一个字符串、多个备选键数组或 [] 禁用。修改后 /reload 成功收到 daemon 回复才重读，没有文件监听或自动重启。整份 JSON 无效时保留上次配置，未知行为忽略，单项无效跳过。</p>
      <Example>{`{
  "app.session.resume": "alt+s",
  "app.prompt.stash": "ctrl+s",
  "app.editor.external": "ctrl+g",
  "tui.input.newLine": ["shift+enter", "ctrl+j"],
  "app.tree.editLabel": "shift+l"
}

VISUAL="code --wait" pylon-agent
EDITOR=vi pylon-agent`}</Example>
      <p>Ctrl+S 保存当前会话的一份草稿，包括折叠粘贴、图片、视频和 shell 模式。随后发送的短消息被接受后，只在输入为空时自动还原。再次空输入 Ctrl+S 也可还原，已有第二份草稿不会被覆盖。切会话另保存当前输入。两者仅在 TUI 进程内存在，断开即失去。</p>
      <p>外部编辑器读取启动环境 VISUAL，非空优先于 EDITOR。命令按空白拆分并把临时 Markdown 文件作为末参数，不解释 shell 引号、管道或变量。带空格路径可用可执行包装脚本。图形编辑器需 wait 选项。成功退出后读回文字、去一个末尾换行、保留媒体，再由用户确认发送。失败保留原草稿，临时文件位于 TMPDIR 或 /tmp 并在结束后删除。</p>
      <p>树 picker 初始设置在每次打开时读取 settings.json，键位在 TUI 启动及 /reload 时读取 keybindings.json。浏览器、树、旁问和审批各自按作用域解释按键，因此应以当前 /hotkeys 和面板提示为准。完整配置入口见<a href="#tech/configuration">配置字典</a>。</p>
      <Evidence paths={["zig/clients/tui/keybindings.zig", "zig/clients/tui/terminal_settings.zig", "zig/clients/tui/prompt_stash.zig", "zig/clients/tui/external_editor.zig", "zig/clients/tui/main.zig", "docs/terminal-bindings.md", "docs/prompt-editor.md", "tests/terminal_bindings.test.ts", "tests/prompt_editor.test.ts"]} />
    </> },
  ],
  files: ["zig/engine/session/store.zig", "zig/engine/session/session_file.zig", "zig/engine/session/tree.zig", "zig/engine/session/archive.zig", "zig/engine/session/image_replay.zig", "zig/engine/agent/steering.zig", "zig/engine/agent/consult.zig", "zig/clients/tui/session_browser.zig", "zig/clients/tui/keybindings.zig", "docs/session-import.md", "tests/session_tree.test.ts", "tests/branch_switching.test.ts"],
}
