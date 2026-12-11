import { Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const goals: Workflow = {
  slug: "goals",
  title: "让 Agent 修复测试、跟进构建",
  summary: "用 /goal 指定验收命令，把失败输出交给下一轮修复。用 /loop 跟进构建进度，或用 /schedule 安排工作日的例行检查。",
  sections: [
    { title: "把完成条件交给测试", body: <>
      <Example>{`/goal --turns 4 --max-gate 2 --gate-timeout 60 修复失败的测试 --gate bun test
/goal status`}</Example>
      <p>每个根会话可以有一个目标。单个回合可以连续调用多次工具，已经移除固定 40 个模型步骤的截止点。这里的 4 指目标可以启动的回合数。还可以用 <code>--tokens</code> 和 <code>--seconds</code> 限制用量和总时长。</p>
      <p>模型在回答末行给出 <code>[GOAL_COMPLETE]</code> 时，daemon 在当前工作区按会话的沙箱模式执行用户指定的命令。退出码为 0 才通过。失败输出会交回模型，剩余预算允许时继续修复。例中的 2 次验收包含首次，每次最多 60 秒。状态里可以看到退出码、输出和停止原因。</p>
    </> },
    { title: "谁拿到了下一轮的执行权", body: <>
      <p>假设刚收到目标时，会话已经累计用了 1,000 个 token。用户另给这个目标 500 个。daemon 要记住两个数：会话历史总量，以及从本轮开始算起的增量。否则用户之前的 1,000 个 token 就会被算进新目标。</p>
      <p><code>long_tasks.drive</code> 每 200 毫秒检查各会话的 <code>due_ms</code>。到点后才进入 <code>tick</code>，在会话的任务锁内读出状态。若已有 worker 或普通会话正忙，就留到下次检查。空闲时先挑到期最早的定时任务，其余机会留给目标续跑。目标拿到机会后，下面三行建立本轮的账本。</p>
      <Example>{`g.turns_used += 1;
g.token_baseline = s.totalTokens();
work.budget = .{ .token_ceiling = g.token_baseline.? +| (g.max_tokens - g.tokens_used) };`}</Example>
      <p>第一次执行时，baseline 为 1,000，ceiling 为 1,500。假设服务端回报这轮使用了 80，<code>settleUsage</code> 用新的会话总量 1,080 减去 baseline，给目标记 80 并清空 baseline。模型用量在响应返回时才能入账，所以单次响应可能越过上限。循环在执行后续工具之前检查 ceiling。</p>
      <p><code>s.tryBegin()</code> 先取得会话执行权，<code>save</code> 再原子写入 <code>long-tasks.json</code>，最后才派发 worker。这样哪怕进程在模型请求途中退出，磁盘上也能看出有一轮已经被领取。<code>restoreSession</code> 看到尚未清空的 baseline 会结算用量，把活动目标转成 paused，留给用户检查工作区。</p>
    </> },
    { title: "第一次验收退出 7，下一轮从哪里得到线索", body: <>
      <p><code>loop.zig</code> 先检查模型响应里还有没有工具调用。只有工具列表为空，才截取回答末行，精确匹配完成标记。这个信号只存在本轮的 budget 里。进入 <code>runGate</code> 后，daemon 从用户最初设置的目标取命令，先把尝试次数加一并保存，再在会话工作目录用 <code>/bin/sh -c</code> 运行它。</p>
      <Sequence id="goal-check" n={1} lanes={["模型回合", "long_tasks.runGate", "工作区 shell"]} steps={[
        [0,1,"末行 [GOAL_COMPLETE]"], [1,2,"尝试 1，执行用户命令"], [2,1,"exit 7 · stderr 有失败信息"],
        [1,0,"把验收结果追加到 history"], [0,1,"下一轮再次报告完成"], [1,2,"尝试 2，同一条命令"], [2,1,"exit 0 · stdout 为 verified"],
      ]} caption="同一个目标连续两次收到完成标记。第一次留下可供模型读取的失败证据，第二次的退出码让 finish 把状态写成 completed。" />
      <p><code>quality_gate.execute</code> 返回包含 cwd、sandbox、exit_code、stdout、stderr 和截断标志的结构体。<code>runGate</code> 把它序列化成一条 assistant 历史记录；<code>finish</code> 把同一结果存入 <code>last_gate</code>。前者供下一轮推理，后者供状态面板和重连后的客户端读取。</p>
      <p><code>tests/long_tasks.test.ts</code> 的两次验收用例正好走这条路径。第一次命令写下 checked 后以 7 退出，第二次读到 checked 后输出 verified。用例还检查第二次模型请求确实带着第一次的失败输出。若将最大尝试次数设为 1，第一次失败就会耗尽验收预算。</p>
    </> },
    { title: "现在查一次构建，稍后再查", body: <>
      <Example>{`/loop 5m 检查当前分支的构建状态`}</Example>
      <p>会话空闲时立即检查，之后每次检查结束再等五分钟。若希望由模型决定何时复查，输入 <code>/loop 检查当前分支的构建状态</code>。每轮结束时，模型可以结束任务，或约在 1 到 60 分钟后再查。</p>
      <p>要复用一份检查清单，可以把步骤写在项目的 <code>.pylon/loop.md</code>，然后输入 <code>/loop 5m</code>。每一轮都会重新读取文件。查找顺序为项目的 <code>.pylon/loop.md</code>、<code>.claude/loop.md</code>，最后是个人的 <code>$PYLON_HOME/loop.md</code>。都没有时，默认检查未完成的工作、待审查的变更和失败的检查。</p>
      <p>循环由本机会话调度，断开终端后仍可随 daemon 运行，创建 30 天后到期。用 <code>/schedule list</code> 查看任务 ID 和下次检查时间，用 <code>/schedule pause ID</code> 暂停，或用 <code>/schedule remove ID</code> 取消。</p>
    </> },
    { title: "关闭终端后继续调度", body: <>
      <Example>{`/schedule cron 30 9 * * MON-FRI 检查待合并的变更
/heartbeat 10m 检查构建进度`}</Example>
      <p>第一条在每个工作日 UTC 09:30 投递提示。一次性任务用 <code>in</code> 或 <code>at</code>，固定周期用 <code>every</code>。到期时如果会话正忙，任务等到空闲再开始。daemon 仍在运行时，可以断开 TUI。</p>
      <p>目标、预算和下次调度时间由 daemon 原子写入会话 artifacts 下的 <code>long-tasks.json</code>。重启时，执行中断的任务会标为暂停，避免重复执行。用 <code>/goal resume</code> 或 <code>/schedule resume ID</code> 恢复相应任务。</p>
    </> },
    { title: "周五的任务错过了，周一会发生什么", body: <>
      <p>定时记录同时保存表达式和 <code>next_at_ms</code>。以工作日 09:30 为例，<code>Cron.parse</code> 把分钟 30、小时 9 和星期一到五分别编码到位集合。<code>nextAfter</code> 从给定时间的下一分钟起查找。先筛日期、再筛小时，用位运算抹去已经过去的分钟，<code>@ctz(matches)</code> 就是本小时第一个仍可用的分钟。</p>
      <Figure n={2} width={720} height={226} label="一条定时记录在领取前、执行中和完成后的持久字段" caption="只看状态文件就能判断重启时的动作。左边的记录可以领取，中间的记录已经开始过，应暂停检查；右边的循环任务等待新的到期时间。">
        <Box x={16} y={40} width={204} name="scheduled" detail="next_at_ms = 周五 09:30" />
        <Box x={258} y={40} width={204} name="running" detail="next_at_ms = null" active />
        <Box x={500} y={40} width={204} name="scheduled" detail="next_at_ms = 下一次匹配" />
        <path d="M220 71 H256 M462 71 H498 M360 102 V118 M360 142 V151" className="d-line" />
        <text x="360" y="136" textAnchor="middle" className="d-label">此时重启</text>
        <Box x={258} y={152} width={204} name="paused" detail="用户检查后可 resume" />
      </Figure>
      <p>若周五到期时 daemon 已关闭，周一重新运行时，记录里仍只有一个过期的 next_at_ms。会话空闲后领取一次，tick 清空 next_at_ms，把状态写成 running。成功结束时 <code>nextRecurrence(now)</code> 从实际结束时间算下一次，所以不会补发停机期间的每一次提示。如果重启时读到的是 running，恢复逻辑会将它暂停，避免重复派发那条已经开始过的提示。</p>
    </> },
  ],
  files: ["zig/engine/agent/long_tasks.zig", "zig/engine/agent/loop.zig", "zig/engine/agent/quality_gate.zig", "zig/engine/agent/cron.zig", "tests/long_tasks.test.ts"],
}
