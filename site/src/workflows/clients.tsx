import { Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const clients: Workflow = {
  slug: "clients",
  title: "从脚本和编辑器运行 Pylon",
  summary: "脚本用 pylon-agent exec 获取回答和退出码，加 --jsonl 可逐行读取事件。支持 ACP 的编辑器可用 pylon-agent acp 打开会话、查看工具调用并答复审批。",
  sections: [
    { title: "脚本如何判断一轮已结束", body: <>
      <Example>{`pylon-agent exec --jsonl "列出最近一次提交涉及的模块"
pylon-agent session status --json`}</Example>
      <p><code>exec</code> 可从 stdin 读入提示，<code>--session ID</code> 可继续已有会话。文本模式输出最终回答，JSONL 模式输出会话快照及本轮事件。<code>turn.accepted</code> 表示已接收，<code>turn.finished</code> 给出结果。成功退出码为 0，失败为 1，中断为 130。普通 exec 遇到待人工确认的操作会自动拒绝。</p>
    </> },
    { title: "同一个 socket 上，怎样认出属于这次 exec 的回答", body: <>
      <p>从一个具体的竞态看起。脚本运行 <code>exec --session ID</code> 时，attach 会先回放旧消息。之后才提交新的问题。如果把收到的第一个 llm.text_done 直接打印，旧会话的最后一句话也可能看起来像新回答。</p>
      <p><code>sessionSnapshot</code> 先注册等待 seq 为 0 的直接回复，再发送 attach 或 create。<code>runHeadlessTurn</code> 取得快照、确认会话空闲，记下 sessionId，再提交 prompt。回调先筛掉其他会话；属于目标会话但早于 <code>turn.accepted</code> 到达的本次事件暂存进 <code>beforeAck</code>。收到确认才开始按顺序消费。这样既能跳过 attach 期间的旧回放，也能接住提交之后抢先到达的事件。</p>
      <Sequence id="exec-status" n={1} lanes={["调用脚本", "runHeadlessTurn", "pylond"]} steps={[
        [0,1,"exec --session ID"],[1,2,"attach → 等快照"],[2,1,"session.snapshot"],[1,2,"prompt.submit"],[2,1,"turn.accepted → 消费缓冲"],
        [2,1,"turn.finished → 记录 outcome"],[2,1,"daemon.status → 确认交接"],[1,0,"输出回答与退出码"],
      ]} caption="快照确定会话，accepted 确定这次提交，finished 确定结果，后续的状态事件表示 daemon 已释放或交接执行权。四个时刻分别解决不同问题。" />
      <p>在 <code>consume</code> 里，每次 llm.usage 会清空上个模型步骤暂存的 answer，llm.text_done 再填入新值。因此先说“我来检查”、调用工具、最后给出结论的一轮，文本模式只输出最后一步的回答。JSONL 模式会在执行中逐行输出事件，调用者可以观察这两次文本。</p>
      <p>收尾处单独判断 <code>accepted &amp;&amp; released</code>。如果已经有 outcome，紧随其后的 running 也可以代表下一项排队任务已经接手。当前脚本此时就能退出，不必等另一个用户的后续任务也变空闲。普通模式的审批请求用原 call_id 返回 reject；Ctrl-C 则发出 interrupt，等到这一轮结束后返回 130。</p>
    </> },
    { title: "编辑器如何接回同一个会话", body: <>
      <p>把编辑器的 ACP 启动命令设为 <code>pylon-agent acp</code>。适配器通过 stdio 提供 ACP v1，为每个打开的会话连接本机 daemon。载入时核对绝对工作目录并回放选中路径的消息。新一轮的文字、思考和 Python 工具事件转换为 <code>session/update</code>，审批转换为 <code>session/request_permission</code>，由编辑器回传单次允许或拒绝。</p>
      <p>每个 ACP 会话绑定一个工作目录，MCP 服务器读取本机 Pylon 配置。要编写自己的协议客户端，用 <code>pylon-agent rpc</code>。stdin 每行写一条 daemon 命令，stdout 返回包含 type、session_id、seq、payload 的信封。控制端按 call_id 答复审批，需要完整回答时应保持输入流打开直到收到 turn.finished。</p>
    </> },
    { title: "把一条 Python 工具事件变成编辑器更新", body: <>
      <p>编辑器通过 <code>session/new</code> 或 <code>session/load</code> 进入 <code>openSession</code>。适配器为会话保存独立的 DaemonClient、busy 和 outcome。load 时先把回放更新收在数组里，等快照确认会话 ID、工作区 realpath 和空闲状态后再向编辑器发送，避免将另一个目录的旧记录提前显示出来。</p>
      <p>同一段文字有两种表示。历史回放中的 llm.text_done 已经是一整句，交给 <code>replayUpdate</code> 发一次；实时输出中的 llm.text_delta 只是一小段，交给 <code>updateFor</code> 逐段发。工具事件用同一个 exec_id（缺少时取 id）串起开始和结束。下面是同一调用在两端的字段摘录，ID 是示例值。</p>
      <Example>{`daemon   ptc.exec_start    {id: "py-1", code: "print(42)"}
ACP      tool_call         {toolCallId: "py-1", status: "in_progress"}
daemon   ptc.exec_end      {id: "py-1", ok: true, stdout: "42"}
ACP      tool_call_update  {toolCallId: "py-1", status: "completed"}`}</Example>
      <Figure n={2} width={720} height={205} label="历史回放和实时输出经过不同映射后进入同一编辑器消息流" caption="恢复会话时每条已完成的回答只回放一次。恢复完成后的实时响应则可连续发送多个小片段，编辑器把它们追加到正在显示的回答中。">
        <Box x={18} y={22} width={220} name="历史 · llm.text_done" detail="一条完整回答" />
        <Box x={18} y={125} width={220} name="实时 · llm.text_delta" detail="一个文本增量" />
        <text x="335" y="48" textAnchor="middle" className="d-label">replayUpdate</text>
        <text x="335" y="151" textAnchor="middle" className="d-label">updateFor</text>
        <path d="M238 58 H401 V101 H474 M238 162 H401 V101" className="d-line" />
        <Box x={475} y={70} width={226} name="agent_message_chunk" detail="session/update 发给编辑器" active />
      </Figure>
      <p>审批用另一种 ID。<code>permission</code> 把 daemon 的 call_id 填进编辑器的 toolCallId，同时附上路径、命令或 diff。编辑器明确选择 allow 才会回传允许；当会话仍忙且连接有效时，其余选择或请求失败都回传拒绝。<code>session/cancel</code> 中断正在执行的回合，<code>session/close</code> 释放本地连接。CLI 测试用编辑器客户端先关闭，再 load 同一 ID，断言下一次模型请求仍带最初的用户输入。</p>
      <p>原生 RPC 桥少了这层事件转换。<code>runRpc</code> 按行解析 stdin，转发命令并把 daemon 原始信封逐行写回。EOF 时它发送带随机 request_id 的 <code>rpc.flush</code>，等到匹配的 <code>rpc.flushed</code> 才断开。这个确认覆盖此前的同步回复；要获取异步模型结果，控制端必须保持 stdin 打开直到本轮结束。</p>
    </> },
    { title: "区分 daemon、日志和安装版本", body: <>
      <Example>{`pylon-agent daemon status --json
pylon-agent daemon logs --lines 50
pylon-agent update --check`}</Example>
      <p>status 向已有 socket 发送 config.get，并用 ps 核对 PID 文件指向的进程，探测期间不会启动 daemon。logs 读取已有本地日志的末尾；缺少日志文件时会说明原因。TUI 的 <code>/logs</code> 可定位当前会话的 journal 和 artifacts。</p>
      <p><code>probeSocket</code> 等待的是 config.snapshot，单纯连上 socket 还不足以确认服务可用。<code>inspectPid</code> 另查 ps 的运行时长和命令名，可以识别 PID 已被其他进程占用。两份证据合并后，socket 响应就报告 running；socket 与 PID 文件都不存在才报告 stopped；其余情况报告 unreachable，同时保留探测细节。</p>
      <p><code>update --check</code> 查询 npm latest 并比较版本。执行 <code>pylon-agent update</code> 才会全局安装并重启 daemon。<code>/changelog</code> 展示本次构建收录的提交记录。</p>
    </> },
  ],
  files: ["src/client/headless-cli.ts", "src/client/acp.ts", "src/client/rpc-cli.ts", "src/client/daemon-diagnostics.ts", "tests/cli.test.ts"],
}
