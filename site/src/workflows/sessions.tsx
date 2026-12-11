import { Arrows, Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const sessions: Workflow = {
  slug: "sessions",
  title: "从历史回合尝试另一种解法",
  summary: "用 /tree 找到要重试的回合，用 /fork --turn ID 从该回合开始前分出另一条对话。要分别保留两套代码改动，可用 --worktree 在独立目录工作。",
  sections: [
    { title: "选择对话起点和工作目录", body: <>
      <Example>{`/tree
/fork --turn 12 尝试另一种修复
/tree 12`}</Example>
      <p>后两条是两种起点。要重新回答第 12 回合，用 <code>/fork --turn 12</code>。要接着它的回答继续，用 <code>/tree 12</code>。daemon 从树形 journal 取出选中路径，在新会话里重建历史，源会话保留。新会话使用新内核，磁盘文件仍是工作区当前内容。<code>/clone</code> 可直接复制当前对话路径。</p>
      <p>两种解法需要分别改文件时，从 shell 启动 <code>pylon-agent --worktree review</code>。首次运行会从当前 HEAD 创建分支和独立检出目录，下次使用同名入口会重开该工作树。</p>
    </> },
    { title: "同一条 turn 记录，怎样切出前后两个位置", body: <>
      <p><code>tree.Point</code> 有 current、before、after 三种取值。turn 记录标出用户输入前的检查点。下面用五个简化的 journal 条目演示：12 是目标回合的入口，13 和 14 属于这一轮；撤销写入 15，指回 11。接下来即使在另一条分支工作，12 仍可通过 by_id 索引找到。</p>
      <Figure n={1} width={720} height={270} label="分支前的第 11 条记录有两个子节点，12 通向旧回答，15 通向撤销后的分支" caption="选择回合 ID 12 时，before 取它的 parent 11；after 取最后一个连续后代 14。正在查看的分支可以另在 15。数字是示例条目 ID。">
        <Arrows id="session-cut" />
        <Box x={16} y={102} width={148} name="11 · 上轮回答" detail="before(12)" active />
        <Box x={234} y={26} width={140} name="12 · turn" detail="用户输入前的标记" />
        <Box x={419} y={26} width={114} name="13 · item" detail="本轮问题" />
        <Box x={562} y={26} width={142} name="14 · item" detail="本轮回答 · after" active />
        <Box x={234} y={181} width={140} name="15 · undo" detail="parent_id = 11" />
        <path d="M164 133 H197 V57 H232 M374 57 H417 M533 57 H560" className="d-line" />
        <path d="M197 133 V212 H231" className="d-line-muted" markerEnd="url(#session-cut-muted)" />
      </Figure>
      <p><code>leafAt</code> 先确认 ID 指向 turn。before 直接返回 <code>turn.parent</code>。after 需要向后扫描，因为 journal 没有回合结束标记。下面是停止条件。遇见不再承接 last 的 parent、新 turn 或撤销重做时，last 就停在前一条。</p>
      <Example>{`if (node.parent != last or node.kind == .turn or node.kind == .undo or node.kind == .redo) break;
last = node.id;`}</Example>
      <p>选定末端后，<code>archive.capture</code> 用 <code>pathSetFrom</code> 找它的祖先，<code>forEachIn</code> 按文件顺序只读这个集合。<code>openCopy</code> 分配新的 session ID，<code>JournalWriter.entry</code> 从 1 开始重新编号，每条都接到副本的上一条。旧工具事件的执行 ID 加上新会话前缀，并移除 vars 字段，避免变量面板把旧进程的变量显示成仍然可用。</p>
      <p>需要两份工作区时，<code>namedWorktree</code> 对 Git 公共目录的真实路径做 SHA-256，取前 16 位作为仓库标识，再拼接用户给的名称。它从 git worktree list 的记录中找目标路径；首次创建执行 <code>git worktree add -b pylon/review … HEAD</code>。这样命名工作树隔离磁盘文件，会话分叉则决定那份文件配哪段对话。关于原 journal 中的 parent 和撤销记录，还可对照<a href="#tech/blog/persistence">会话持久化的实现图</a>阅读。</p>
      <p><code>tests/session_tree.test.ts</code> 特意在撤销后另开一轮，手动改写一个 sentinel 文件，再从已离开的分支分别执行 before 和 after。断言同时检查了新会话最后一条回答、原 journal 的完整字节和 sentinel 的内容。这三个观察点分别对应对话选对、源记录保留和工作区文件保留。</p>
    </> },
    { title: "决定消息何时交给模型", body: <>
      <p><code>/steer 先查序列化</code> 在模型步骤边界交付，工具调用与返回值始终成对。<code>/queue 再检查导入</code> 等当前回合结束，按投递顺序开新回合。另一个终端也能用 <code>pylon-agent send ID --follow-up 消息</code> 排队，<code>stop ID</code> 清空待处理输入并中断当前回合。</p>
      <p><code>/btw 为什么选这个文件</code> 会复制当时的主对话上下文，发起禁用工具的旁问。回答仅回到发起请求的连接，后续旁问可继续追问。<code>/btw cancel</code> 取消当前旁问，<code>/btw clear</code> 清空旁问历史。切换会话或断线也会清空这段内存记录。</p>
    </> },
    { title: "工具跑到一半时，谁可以写入历史", body: <>
      <p>设模型刚请求运行 Python，用户此时输入 steer。立即把新消息写进历史，会拆开模型的 function_call 和它的 output。<code>steering.receive</code> 于是先尝试占用空闲会话；若正忙，便在会话锁内复制文本进队列，记录 <code>steer and accepts_steer</code> 的结果。这个布尔值决定消息还有没有机会进入本轮。</p>
      <Sequence id="steer-boundary" n={2} lanes={["终端", "Session.steering", "当前回合"]} steps={[
        [0,1,"/steer 先检查输出"], [0,1,"/queue 再检查导入"],[2,1,"工具结果已配对，inject()"],[1,2,"取出 steer，追加 user item"],
        [2,1,"本轮结束，finish()"],[1,2,"队首 follow-up 接手下一轮"],
      ]} caption="两条消息可同时在队列里。只有回合线程在工具步骤的边界把 steer 写进 history。finish 把执行权直接移交给最早的后续提示。" />
      <p><code>takeSteer</code> 在锁内找到第一条带标记的消息并移除。到了最后一个步骤，如果队列已经没有可注入消息，就在同一把锁内关闭 accepts_steer；刚好随后到达的消息仍可排入下一轮。<code>finish</code> 把剩余标记清零，取出最早一条，直接交接 busy 槽位。队列为空才广播 idle。</p>
      <p>旁问走另一条路。<code>consult.Chat.ask</code> 在锁内复制当时的主历史，再加入该连接已有的旁问问答。此刻主历史可能只有调用、还没有结果；<code>Question.complete</code> 把这类工具记录改写成带标记的引用文本，用 <code>with_tools = false</code> 发起独立请求。返回时检查 <code>chat.active == q</code>，因此取消或清空之后才到达的旧答案不会重新出现在界面上。</p>
    </> },
    { title: "找回、导出和分享", body: <>
      <p><code>session list</code> 默认列出当前工作区，<code>resume ID</code> 打开指定会话，<code>-c</code> 接回最近会话。TUI 里用 <code>/rename</code> 命名，<code>/copy</code> 复制最近回答，<code>/copy all</code> 复制对话。</p>
      <p><code>/export</code> 默认写出独立 HTML。要迁移可续聊的模型记录和工具结果，用 <code>/export review.jsonl</code>，再用 <code>/import review.jsonl</code> 建立新会话。Markdown 导入导出保留可读文本。<code>/share gist</code> 则调用本机已登录的 gh 上传 Markdown，任何持链接者都可阅读。</p>
    </> },
  ],
  files: ["zig/engine/session/actions.zig", "zig/engine/session/tree.zig", "zig/engine/session/archive.zig", "zig/engine/agent/steering.zig", "zig/engine/agent/consult.zig", "src/client/workspace-tools.ts", "tests/session_tree.test.ts"],
}
