import { Arrows, Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const factory: Workflow = {
  slug: "factory",
  title: "把工作拆给多个子 Agent",
  summary: "并行派子 Agent 调查不同模块，在 /rlm 查看进度。需要先定位文件、再交给另一个 Agent 审查时，可以用 machine.toml 声明依赖，在本机运行 Factory 工作流。",
  sections: [
    { title: "把新线索交给同一个子任务", body: <>
      <Example>{`child = await rlm.spawn("定位处理会话导出的函数")
await rlm.send(child["id"], "同时检查 Markdown 的处理路径")
print(await rlm.wait(child["id"]))`}</Example>
      <p><code>rlm.agents()</code> 列出可联系的父、子和同级任务。发给忙碌子任务的消息按到达顺序排队，已结束的子任务可沿用对话再开一轮，Python 变量随原内核结束。根会话用 <code>await rlm.inbox()</code> 取走自己的消息。<code>/rlm-max-depth</code> 调整整棵树的递归上限，范围 0–8，设置随根会话持久化。</p>
    </> },
    { title: "校验任务图，再启动子会话", body: <>
      <Example>{`pylon-agent factory validate ./review --params '{"topic":"会话导出"}'
pylon-agent factory run ./review --params '{"topic":"会话导出"}' --json`}</Example>
      <p>假设 review 目录有 format-1 的 <code>machine.toml</code>、声明的 topic 参数和节点提示文件。validate 在本地 Python 中检查参数、环、依赖和输出端口。run 新建根会话，父 Python 单元根据 <code>next</code> 并行派发就绪节点，在 <code>join</code> 等齐前序节点。每个 Agent 节点只运行一次。</p>
      <details>
        <summary>查看两节点的 review/machine.toml 示例</summary>
        <Example>{`format = 1
name = "review"
version = 1
description = "定位文件，再审查实现"

[params]
topic = { type = "text" }

[states.locate]
entry = true
agent = { prompt = "prompts/locate.md" }
outputs = { paths = "json" }
next = "review"

[states.review]
agent = { prompt = "prompts/review.md" }
inputs = { paths = "locate.paths" }`}</Example>
        <p>在同一目录创建 prompts/locate.md 和 prompts/review.md，分别填入以下两条提示。</p>
        <Example>{`查找与 {{topic}} 有关的文件，把相对路径存入列表 paths，再调用 await rlm.factory.emit(paths=paths)。
审查 {{paths}} 中的实现，列出文件位置和发现的问题。`}</Example>
      </details>
      <p>定位节点发出的路径列表会经过 JSON 类型校验。daemon 保管绑定值，评审节点既可以在提示中引用 paths，也可调用 <code>await rlm.factory.inputs()</code> 读取它。父单元只会向原子任务补要一次缺失的输出。</p>
    </> },
    { title: "一次 join 到底在等什么", body: <>
      <p>把上面的两节点例子扩成三节点：source 找实现，tests 找测试，review 同时依赖它们。<code>factory_machine.dependencies</code> 先从每个节点的 next 反向建立前驱集合；声明的 join 必须与实际入边吻合。前驱表交给 Python 的 <code>TopologicalSorter</code> 检查环。按拓扑顺序访问时，父节点的祖先集合已经算好，可以验证每个形如 source.paths 的绑定确实指向上游声明的端口。拼错端口名会在启动第一个子任务前报错。</p>
      <Figure n={1} width={720} height={230} label="source 和 tests 是两个入口，review 要等待两个前驱均完成" caption="两条入边各对应一个前驱。即使 source 已经交付路径，tests 尚未完成时，review 仍然保持 pending。">
        <Arrows id="factory-join" />
        <Box x={22} y={22} width={202} name="source · done" detail="paths = [loop.zig]" active />
        <Box x={22} y={145} width={202} name="tests · active" detail="尚未交付 cases" />
        <path d="M224 53 H325 V112 H460" className="d-line" markerEnd="url(#factory-join-ink)" />
        <path d="M224 176 H325 V112" className="d-line-muted d-dash" />
        <Box x={465} y={81} width={230} name="review · pending" detail="所需前驱 = {source, tests}" />
        <text x="365" y="99" className="d-label">join</text>
      </Figure>
      <p>父 Python 单元用 <code>rows</code> 保存每个节点的报告，用 <code>active</code> 把 daemon 的任务 ID 映射回节点名，用 <code>done</code> 记录已经通过输出校验的节点。下面是 <code>FactorySDK.run</code> 的准入条件；Python 集合的 ≤ 表示“左边是右边的子集”。</p>
      <Example>{`if rows[sid]["status"] != "pending" or not machine.predecessors[sid] <= done:
    continue`}</Example>
      <p>在图中，review 的前驱集合有两个元素，而 done 里只有 source。等 tests 也进入 done，调度器才沿两个输入绑定，从 <code>rows[producer]["outputs"][port]</code> 取值，把参数与输入合并进 context，再调用 <code>rlm.spawn</code>。达到 max_parallel 会停止这一轮派发，父单元转去 collect；这只限制本机这张图的在途节点，实际运行还要等 daemon 的全局子任务槽位。</p>
    </> },
    { title: "模型回答了“找到了”，为什么节点还没完成", body: <>
      <p>子 Agent 的最终文字回答保存在 result。下游要消费的 paths 另有声明的类型和端口名。<code>FactorySDK.emit</code> 先取当前子任务的输出声明，逐字段校验。Zig 的 <code>factoryEmit</code> 在调度器锁内找到这个运行中的任务，将新字段合并到它的 <code>factory_outputs</code> JSON，再替换旧值。多次 emit 同一端口会留下最后一次的值。</p>
      <Sequence id="factory-outputs" n={2} lanes={["父 Python 单元", "Zig 调度器", "定位子任务"]} steps={[
        [0,1,"spawn · 附输入和端口声明"],[1,2,"启动子会话"],[2,1,"回合结束，只留下文字回答"],
        [0,1,"collect 后读取 outputs"],[0,1,"send 同一个任务 ID 补交 paths"],[2,1,"emit(paths=…)"],[1,0,"下一次收集取得类型化输出"],
      ]} caption="父单元只向缺少输出的原子任务提醒一次。再次收集到完整输出后，才把节点加入 done 并唤醒依赖它的后继。" />
      <p>父单元每次最多等 250 毫秒收集状态，有时间预算时还会取剩余时间与 250 毫秒的较小值。已结束但输出缺失的节点先记入 <code>prompted</code>，通过 <code>rlm.send(task_id, …)</code> 唤醒原会话；第二次仍然缺失才报告 failed。这个追问沿用任务 ID，因此不消耗新子任务名额。</p>
      <p><code>RlmScheduler.send</code> 对 running 任务只追加 followups；对 done 任务重新安排 runSubagent，清掉旧 result 和 terminal 标记。子任务每轮结束会关闭 Python 内核。因此续问保留对话和 daemon 保存的端口值；如果上一轮只把 paths 留在局部变量中，下一轮就需要重新取得它。</p>
    </> },
    { title: "读取结束报告", body: <>
      <p>报告包含根会话 ID、各节点状态、输出和已启动的子任务 ID。并发数、子任务总数、转移次数或时长由运行配置约束。预算耗尽时父单元返回 <code>budget_exceeded</code>，已经启动的子任务可用 <code>await rlm.collect([id])</code> 查询。再次 run 会从头开始。当前支持前台 Agent 任务图，项目 Python 节点和循环会在校验时报错。</p>
      <p>端到端用例将 n = 41 送给 left 和 right 两个真实子内核。两边分别交付整数 total = 42 和文本 label = calculated。汇合节点最终读到 “Summarize 42 and 42 (calculated).”，报告中 children 为 3，transitions 为 1。两个入口和一个汇合共启动三个子任务，只有汇合节点消耗了一次非入口转移。</p>
      <p>另一条用例把时长设为 1 秒。到点时 slow 已经启动、finish 尚未就绪，报告分别保留 active 和 pending。父单元之后用 collect 收到同一 ID 的 done 结果；finish 仍需要新的图运行才能启动。这里分清了两件事：父单元已经结束这次调度，daemon 仍管理之前派发的子任务。</p>
      <p>CLI 在 stdin 和 stderr 都连接终端时逐项询问审批，可以输入 <code>y</code> 单次放行。重定向其中任意一路后，待审批操作会被拒绝。</p>
    </> },
  ],
  files: ["python/ptc_worker/sdk/factory_machine.py", "python/ptc_worker/sdk/factory.py", "zig/engine/agent/rlm/scheduler.zig", "tests/factory_cli.test.ts", "tests/e2e_daemon.test.ts"],
}
