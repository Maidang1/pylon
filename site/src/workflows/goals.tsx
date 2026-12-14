import { Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const goals: Workflow = {
  slug: "goals",
  title: "持续目标、自治验收与定时检查",
  summary: "为持续目标设置预算和验收命令，为单次请求配置自治续跑，再用 loop、heartbeat、cron 和 schedule 安排后续检查。这里说明每种入口的参数、调度过程、持久化位置与恢复行为。",
  sections: [
    { title: "先确定这项工作何时继续", body: <>
      <p>目标、自治请求和定时任务都有各自的完成条件。持续目标适合跨回合修复，自治请求适合一次提交内反复验收，周期检查适合等待外部状态变化。它们共享根会话的历史和工作区，受当前权限模式约束。以下 CLI 示例中的 <code>latest</code> 选择当前工作区最近的会话，也可以替换成明确的会话 ID。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>入口</th><th>执行目的</th><th>首次运行与结束条件</th></tr></thead><tbody>
        <tr><td><code>/goal</code></td><td>持续推进一个目标</td><td>空闲后开始，完成标记与可选 gate 决定完成，预算限制续跑</td></tr>
        <tr><td><code>--autonomous-gate</code></td><td>在一次普通 prompt 内修复并验收</td><td>立即提交，按序通过全部 gate 后成功</td></tr>
        <tr><td><code>/loop</code></td><td>立即检查，再按间隔或模型建议复查</td><td>首次立即到期，最长保存 30 天，可由模型停止自定间隔的 loop</td></tr>
        <tr><td><code>/heartbeat</code></td><td>定期提醒现有会话</td><td>首个间隔后或下一个 UTC 匹配分钟，可注入正在执行的回合</td></tr>
        <tr><td><code>/cron</code>、<code>/schedule</code></td><td>安排独立的提示回合</td><td>到点等待会话空闲，一次性或重复执行</td></tr>
      </tbody></table></div>
      <p>持久目标与调度记录由 <code>zig/engine/agent/long_tasks.zig</code> 管理。单次自治请求由 <code>zig/engine/agent/autonomous.zig</code> 管理，其配置随本次 <code>prompt.submit</code> 传入。关闭 TUI 后，已接收的后台工作仍依赖本机 daemon 持续运行。跨功能的设置入口和字段索引见<a href="#tech/configuration">配置字典</a>。</p>
    </> },
    { title: "为持续目标设置验收与预算", body: <>
      <Example>{`/goal --turns 4 --tokens 50000 --seconds 900 --max-gate 2 --gate-timeout 60 修复失败的测试 --gate bun test
/goal status
/goal pause
/goal resume --turns 3
/goal complete
/goal clear`}</Example>
      <p>预算选项放在目标前面，<code>--gate</code> 后的整段文本是 shell 命令。一个根会话同时保存一个 goal，活动目标不能被另一个目标直接覆盖。<code>pause</code> 暂停，<code>complete</code> 由用户手动标记完成，<code>clear</code> 删除目标。<code>resume</code> 保留目标和未覆盖的限制，清空已用回合、token、验收次数与上次 gate，重新设置开始时间。</p>
      <Example>{`pylon-agent --goal "修复失败的测试" --goal-token-budget 50000
pylon-agent goal --json latest --turns 4 --seconds 900 "修复失败的测试" --gate "bun test"
pylon-agent goal latest status --json
pylon-agent goal latest resume --turns 3`}</Example>
      <p><code>--goal</code> 创建新会话并打开 TUI。<code>goal ID</code> 操作已有会话。CLI 的 <code>autonomous ID</code> 仍是 goal 别名，单次请求的自治选项使用 <code>--autonomous-*</code>。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>CLI 选项与协议字段</th><th>默认值</th><th>含义与范围</th></tr></thead><tbody>
        <tr><td><code>objective</code></td><td>必填</td><td>去除首尾空白后必须非空</td></tr>
        <tr><td><code>--turns / max_turns</code></td><td>8</td><td>目标领取的回合数，一个回合可以包含多次模型响应和工具调用</td></tr>
        <tr><td><code>--tokens / max_tokens</code></td><td>100000</td><td>目标回合期间的会话报告用量增量</td></tr>
        <tr><td><code>--seconds / max_seconds</code></td><td>1800</td><td>从设置或恢复时起计算的墙钟秒数，包含等待时间</td></tr>
        <tr><td><code>--gate / gate</code></td><td>null</td><td>用户提供的非空 shell 命令，不能含 NUL。协议传 null 可清除</td></tr>
        <tr><td><code>--max-gate / max_gate</code></td><td>3</td><td>总验收次数，包含首次</td></tr>
        <tr><td><code>--gate-timeout / gate_timeout_seconds</code></td><td>120</td><td>每次验收的秒数限制</td></tr>
      </tbody></table></div>
      <p>上述五个预算数字使用 <code>long_tasks.positive</code> 校验，范围为 1 到 9,007,199,254,740,991 的整数。设置成功后立即写入 <code>$PYLON_HOME/session-artifacts/&lt;session-id&gt;/long-tasks.json</code>，默认 home 为 <code>~/.pylon</code>。状态还包含 <code>status</code>、<code>reason</code>、<code>turns_used</code>、<code>tokens_used</code>、<code>gate_attempts</code> 与 <code>last_gate</code>。</p>
      <Example>{`{"type":"goal.set","payload":{"objective":"修复失败的测试","max_turns":4,"max_tokens":50000,"max_seconds":900,"gate":"bun test","max_gate":2,"gate_timeout_seconds":60}}
{"type":"long_tasks.get","payload":{}}`}</Example>
    </> },
    { title: "目标如何领取下一轮并记录用量", body: <>
      <p><code>long_tasks.drive</code> 每 200 毫秒检查到期会话。<code>tick</code> 持有会话的任务锁，先处理截止时间，确认没有长任务 worker 且会话空闲，再选择最早到期的 schedule，剩余机会用于 goal。正在等待的定时检查可以在两轮目标续跑之间获得执行机会。</p>
      <Example>{`g.turns_used += 1;
g.token_baseline = s.totalTokens();
work.managed = .{ .goal = .{
    .token_ceiling = g.token_baseline.? +| (g.max_tokens - g.tokens_used)
} };`}</Example>
      <p>例如会话历史已有 1,000 token，本目标还剩 500 token，本轮 ceiling 就是 1,500。<code>Goal.settleUsage</code> 在结束时用新的会话累计量减去 baseline，再清空 baseline。该计数取自当前会话的 provider 用量。子任务与 Factory 的用量可在会话树统计中另行查看。模型响应返回后才知道用量，因此最后一次响应可能越过目标上限。</p>
      <p><code>s.tryBegin()</code> 取得会话执行权后，<code>save</code> 先以原子写保存领取记录，再派发 worker。<code>loop.runManagedPrompt</code> 接收本轮 goal 限制。模型结束回答且没有工具调用时，末行 <code>[GOAL_COMPLETE]</code> 表示请求完成，<code>[GOAL_BLOCKED]</code> 使目标暂停等待输入。没有 gate 的目标会把完成信号记为模型报告完成。</p>
      <p>验收未通过时，剩余回合和时间允许就继续。用量、回合或 gate 次数耗尽会进入 <code>exhausted</code>，真实执行失败进入 <code>failed</code>。目标的时间截止在 daemon tick 中也会触发中断。每个状态变化通过 <code>long_tasks.state</code> 发布。</p>
    </> },
    { title: "验收失败怎样成为下一轮的修复依据", body: <>
      <Sequence id="goal-check" n={1} lanes={["模型回合", "long_tasks.runGate", "工作区 shell"]} steps={[
        [0,1,"末行 [GOAL_COMPLETE]"], [1,2,"保存尝试次数，执行 gate"], [2,1,"exit 7 与诊断输出"],
        [1,0,"将验收结果追加到 history"], [0,1,"修复后再次请求完成"], [1,2,"执行同一条用户命令"], [2,1,"exit 0，目标完成"],
      ]} caption="每次 gate 的结果同时进入历史和目标状态，重连后的客户端也能看到上次验收依据。" />
      <p><code>runGate</code> 先把 <code>gate_attempts</code> 加一并保存，再调用 <code>quality_gate.execute</code>。命令以 <code>/bin/sh -c</code> 在会话工作区运行，采用会话权限对应的沙箱。需要的沙箱不可用时，结果明确记录 error。用户应提供可验证工作结果的命令，并在使用 gate 前退出 plan 模式。</p>
      <p>结果保存 <code>status</code>、<code>exit_code</code>、<code>cwd</code>、<code>sandbox</code>、<code>duration_ms</code>、<code>stdout</code>、<code>stderr</code> 与 <code>truncated</code>。执行器配置 4096 字节的输出捕获上限，超限保留截断标记。超时会终止进程组。目标把序列化结果写成 assistant 历史记录，<code>finish</code> 保存 <code>last_gate</code>，下一轮即可读取失败原因。</p>
      <p>Python 的 <code>goal</code> 对象适合模型读取预算、创建用户请求的持续目标和报告完成。它只能用于普通根会话，子任务与 Factory driver 会被拒绝。SDK 的创建接口仅接收目标和可选 token 预算，其余限制采用上述默认值。</p>
      <Example>{`current = await goal.get()
print(current["goal"], current["remaining_tokens"])
# 仅在没有待处理目标且用户要求开始持续工作时创建
created = await goal.create("整理测试失败原因", token_budget=20000)
# 完成工作后提交完成信号
receipt = await goal.complete()
print(receipt.get("gate_pending"))`}</Example>
      <p><code>task_sdk.zig</code> 拒绝覆盖 active、paused 或 exhausted 目标。带用户 gate 的目标只能在其目标回合内提交完成信号，此时返回 <code>gate_pending=true</code>，后续仍执行验收。SDK 没有设置或修改 gate 命令的参数。</p>
    </> },
    { title: "为一次普通请求配置自治 gate", body: <>
      <Example>{`pylon-agent exec --autonomous-gate "test -s result.json" \\
  --autonomous-gate "python3 -m json.tool result.json >/dev/null" \\
  --autonomous-gate-retries 2 --autonomous-max-turns 20 \\
  "生成 result.json 并检查格式"

pylon-agent --autonomous-gate "bun test" "修复失败的测试"
# 交互界面中的控制命令
/autonomous on
/autonomous status
/autonomous off`}</Example>
      <p>任意 <code>--autonomous</code> 选项都会启用自治请求。TUI 设置附在本会话随后提交的普通 prompt 上，每个新 prompt 重新计数，切换会话会清除设置。<code>off</code> 清除模式并中断当前自治请求。配置保存在 TUI 内存与当次请求中，执行结果写入 <code>turn.outcome.payload.autonomous</code>，没有独立的持久恢复任务。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>选项后缀与协议字段</th><th>默认值</th><th>计数含义</th></tr></thead><tbody>
        <tr><td><code>--autonomous-gate / gates</code></td><td>空数组</td><td>可重复传入，按提供顺序检查</td></tr>
        <tr><td><code>gate-retries / gate_retries</code></td><td>3</td><td>每个失败 gate 可额外尝试的次数</td></tr>
        <tr><td><code>gate-timeout-ms / gate_timeout_ms</code></td><td>300000</td><td>一次 gate 的进程超时，单位毫秒</td></tr>
        <tr><td><code>max-continuations / max_continuations</code></td><td>3</td><td>初始请求之后追加的续跑提示数</td></tr>
        <tr><td><code>max-turns / max_turns</code></td><td>12</td><td>模型响应次数，含工具调用响应</td></tr>
        <tr><td><code>max-tokens / max_tokens</code></td><td>80000</td><td>输入减 cache read，再加输出</td></tr>
        <tr><td><code>timeout-ms / timeout_ms</code></td><td>1800000</td><td>本次 prompt 的总经过时间</td></tr>
      </tbody></table></div>
      <p>表中后缀均加在 <code>--autonomous-</code> 后。CLI 数字只接受正十进制整数。retries、continuations 和 turns 使用 u32，上限 4,294,967,295，其余数字校验到 i64 正数范围。协议还支持可选 <code>continuation_prompt</code>，以及默认 1,500,000 毫秒的 <code>subagent_keep_alive_ms</code>。后者范围 0 到 2,147,483,647，0 关闭定时询问子任务进度的续跑提示。这两个字段没有对应的 CLI 选项。</p>
      <Example>{`{"type":"prompt.submit","payload":{"text":"修复失败的测试","literal":true,"autonomous":{"gates":["bun test"],"gate_retries":2,"gate_timeout_ms":60000,"max_continuations":3,"max_turns":20,"max_tokens":80000,"timeout_ms":900000}}}`}</Example>
      <p><code>autonomous.Run.account</code> 每次模型响应记录用量。<code>afterAnswer</code> 等待当前子任务和后台执行收敛，再逐项运行 gate，首个失败即停止本次检查。失败诊断作为 user continuation 留在同一 turn 中，下次回答后从第一条 gate 重新检查。可用 Git 快照证明工作区自上次失败后完全未变时，会跳过那条失败命令并消耗一次重试。无法取得可靠快照时正常执行。</p>
      <p>最后一个允许的模型响应完成回答后，gate 全部通过仍可成功。没有配置 gate 时会继续到限制并报告失败，headless 退出码为 1，<code>-o</code> 文件仅在成功时写出。进行中的 HTTP 请求可能超过时间预算后才返回，gate 使用独立进程超时。普通请求的单条 <code>--gate</code> 与自治请求不能一起使用。状态中的 reason 包括 <code>gatePassed</code>、<code>gateRetryExhausted</code>、<code>maxContinuations</code>、<code>maxTurns</code>、<code>maxTokens</code> 和 <code>timeoutMs</code>。</p>
    </> },
    { title: "loop 立即检查，再决定复查时间", body: <>
      <Example>{`/loop 5m 检查当前分支的构建状态
/loop 检查当前分支的构建状态
/loop 5m
/schedule list
/schedule pause JOB_ID
/schedule resume JOB_ID
/schedule remove JOB_ID

pylon-agent loop latest 5m "检查当前分支的构建状态"`}</Example>
      <p><code>loop.add</code> 创建一个立即到期的 schedule。指定正整数间隔后，每轮完成再等待相应秒数，支持 <code>s</code>、<code>m</code>、<code>h</code>、<code>d</code>。未提供间隔时启用 self-paced 模式，模型末行需要写 <code>[LOOP_WAIT N]</code> 或 <code>[LOOP_STOP]</code>。N 范围为 60 到 3600 秒，缺失或非法标记会暂停该 loop。</p>
      <p>prompt 留空时，<code>preparePrompt</code> 每次触发都会依次读取项目 <code>.pylon/loop.md</code>、<code>.claude/loop.md</code>、个人 <code>$PYLON_HOME/loop.md</code>。使用首个存在的文件，文件需为非空 UTF-8 文本且路径留在对应根目录。都不存在时，内置提示检查未完成工作、待审查改动和失败检查。可把下面文本保存到项目清单文件。</p>
      <Example>{`检查当前分支的构建结果。
如果仍在运行，报告最近进度和需要再次检查的时间。
如果已结束，汇总失败项或通过证据，并说明后续工作。`}</Example>
      <p>状态文件保存 <code>loop_expires_at_ms</code>，固定为创建时刻加 30 天。暂停和恢复不会延长这个期限。loop 沿用 schedule 的管理命令，不能配置 heartbeat 的 delivery mode，也没有独立的 token 预算参数。</p>
    </> },
    { title: "heartbeat 在模型步骤之间提醒", body: <>
      <Example>{`/heartbeat --steer 10m 检查构建是否结束
/heartbeat --every 30m --follow-up 汇总审查进度
/heartbeat --every "0 9 * * 1" --steer 检查周一待办
/heartbeat status
/heartbeat pause
/heartbeat resume
/heartbeat clear
/heartbeats

pylon-agent heartbeat latest --follow-up 10m "检查构建是否结束"
pylon-agent heartbeat --json latest list`}</Example>
      <p>heartbeat 默认每 300 秒触发，默认 <code>steer</code>。TUI 接受的间隔至少 10 秒，原生 <code>schedule.add</code> 和 Python SDK 仍接受正整数秒。TUI 再次创建会替换本会话默认 heartbeat，独立 CLI 提醒与模型创建的提醒继续保留。无 ID 的控制优先选择 TUI 默认提醒，其次选择唯一的用户提醒，多个候选时要求明确 ID。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>字段</th><th>默认与取值</th><th>生效过程</th></tr></thead><tbody>
        <tr><td><code>delivery_mode</code></td><td><code>steer</code> 或 <code>follow_up</code></td><td>steer 在完整模型步骤结束后注入，follow_up 等到空闲</td></tr>
        <tr><td><code>every_seconds</code>、<code>cron</code></td><td>选择一个，默认间隔 300 秒</td><td>首次等待一个间隔或下个匹配分钟，cron 固定 UTC</td></tr>
        <tr><td><code>prompt</code></td><td>必填非空文本</td><td>保存为检查指令，每次领取时读取</td></tr>
        <tr><td><code>current_heartbeat</code></td><td>原生协议默认 false</td><td>TUI 设置 true，替换之前的用户默认提醒</td></tr>
        <tr><td><code>agent_owned</code>、<code>label</code></td><td>用户任务默认 false、null</td><td>由 SDK 创建时设置所有权，可附显示名称</td></tr>
      </tbody></table></div>
      <p><code>long_tasks.injectHeartbeat</code> 只在本轮允许 steer、没有取消且没有待处理人工 steering 时领取，先保存 running 和清空 next_at_ms，再记录提示。工具调用和结果配对完成后才会注入。独立 shell、压缩阶段和已由 heartbeat 占用的回合会延后其他提醒。steer 领取的任务在会话第一次回到空闲时重新计时，一轮慢请求期间每个任务只注入一次。</p>
      <p>pause 或 stop 可以撤回尚未投递的检查。如果该 heartbeat 启动了自己的回合，还会中断这个回合。已经进入另一回合历史的指令继续保留。Esc 会暂停正在运行及已经到期的 heartbeat，尚未到期的任务继续排期。resume 从当前时刻重新等待间隔或下一个匹配分钟。</p>
      <p><code>/heartbeats</code> 显示 daemon 各工作区根会话中显式设置 delivery mode 的重复任务，支持查看、暂停、恢复和停止。归档会话的提醒仍在列表里。普通 schedule、loop 和没有 delivery mode 的旧任务在所属会话的 <code>/schedule</code> 管理。</p>
      <Example>{`{"type":"schedule.add","payload":{"prompt":"检查 CI","every_seconds":300,"delivery_mode":"steer","current_heartbeat":true}}
{"type":"heartbeat.list","payload":{}}
{"type":"heartbeat.manage","payload":{"session_id":"SESSION_ID","id":"JOB_ID","action":"pause"}}`}</Example>
      <p>原生 JSON 接口通过 <code>heartbeat.list_result</code> 返回完整列表。manage 需要列表中的 session_id 与 id，action 支持 <code>pause</code>、<code>resume</code>、<code>stop</code>。重启旧 daemon 后应检查列表确实返回 delivery_mode，旧版本可能把新字段忽略为普通 schedule。</p>
    </> },
    { title: "Python 创建的提醒与用户提醒分别管理", body: <>
      <Example>{`reply = await rlm_heartbeat.create(
    "检查测试进程，结束后汇总并删除提醒",
    interval="5m", label="tests", delivery_mode="follow_up",
)
job_id = reply["heartbeat"]["id"]
print(await rlm_heartbeat.list(include_inactive=True))
await rlm_heartbeat.update(job_id, status="pause")
await rlm_heartbeat.update(job_id, status="resume")
print(await rlm.inbox.read(inbox_class="heartbeat"))
await rlm_heartbeat.delete(job_id)`}</Example>
      <p><code>python/ptc_worker/sdk/tasks.py</code> 提供 create、list、update、delete。instruction 必填，interval 默认 5 分钟，label 默认空，delivery_mode 默认 steer，允许 <code>follow-up</code> 写法并转换为 <code>follow_up</code>。interval 接受正整数及秒、分、小时、天的单位，SDK 当前只创建固定间隔提醒。update 的 status 为 pause 或 resume，至少提供一个变更字段。list 的 include_inactive 默认 false，设 true 后也返回完成或取消记录。</p>
      <p>这组操作仅面向普通根会话。<code>task_sdk.heartbeat</code> 只匹配当前根会话的 agent_owned 记录，模型无法通过此接口更新用户提醒。delete 将记录标为 cancelled，用户默认提醒的 clear 会移除记录。时间字段由 SDK 转成 UTC ISO 字符串。</p>
      <p>到期时 <code>task_sdk.fire</code> 先把完整指令存进根会话 <code>inbox.json</code>，类别为 <code>heartbeat</code>，再向模型投递读取提示。<code>rlm.inbox.read</code> 会消费匹配的未读指令。更新和删除影响后续调度，已经写入 inbox 或历史的内容继续保留。</p>
    </> },
    { title: "cron 和 schedule 的时间语义", body: <>
      <Example>{`/cron in 20m -- 检查 CI 结果
/cron each 2 hours -- 检查审查队列
/cron at 2099-01-01T09:00:00Z -- 准备发布
/cron add @daily -- 汇总昨天的变更
/cron "0 9 1-7 * 1" -- 检查每月第一个星期一的待办
/cron list
/cron pause JOB_ID
/cron resume JOB_ID
/cron cancel JOB_ID

/schedule every 10m 检查构建进度
/schedule cron 30 9 * * MON-FRI 检查待合并变更
pylon-agent schedule add latest every 10m -- "检查构建进度"
pylon-agent schedule list --all --json`}</Example>
      <p><code>/cron</code> 每次新增独立任务，裸命令列出当前任务。<code>in</code> 使用分钟、小时或天，重复间隔要求单位且至少 10 秒。<code>at</code> 使用未来 ISO 时间，没有偏移时按 UTC 处理。<code>--</code> 标明表达式结束，使以时间开头的提示也能完整保留。<code>@hourly</code>、<code>@daily</code>、<code>@weekly</code>、<code>@monthly</code> 展开成五字段 UTC 表达式，每周别名使用星期日。</p>
      <p>五字段依次为分钟 0–59、小时 0–23、月内日期 1–31、月份 1–12、星期 0–7，0 和 7 均表示星期日。支持星号、逗号列表、范围、步长和英文月份／星期缩写。<code>Cron.parseWithRules</code> 将字段编成位集合，<code>nextAfter</code> 从严格晚于当前时间的下一整分钟开始查找。</p>
      <p><code>/cron</code> 和日历 heartbeat 设置 <code>prime_cron=true</code>，月内日期和星期需要同时匹配，并只搜索后续 366 天。旧 <code>/schedule cron</code> 与 CLI schedule 保留 Unix 日期规则，两项都受限时满足其中一项即可，规则随记录持久化。上例第一个星期一的写法应使用 <code>/cron</code>。旧 <code>/schedule at</code> 未写偏移时使用本机时区，跨入口复制时间时应显式附上 Z 或偏移。</p>
      <Example>{`{"type":"schedule.add","payload":{"prompt":"检查每月第一个星期一的待办","cron":"0 9 1-7 * 1","prime_cron":true,"timezone":"UTC"}}
{"type":"schedule.add","payload":{"prompt":"准备发布","at_ms":4070941200000}}`}</Example>
      <p>原生 schedule.add 的 <code>at_ms</code>、<code>every_seconds</code>、<code>cron</code> 必须恰好提供一个，timezone 只接受 UTC。客户端验证一次性时间在未来，daemon 收到到期时间后在空闲时领取。one-shot 完成后进入 completed。循环间隔从实际完成时间重新计算，cron 从完成时刻找下一个匹配分钟。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>调度字段</th><th>默认与范围</th><th>用途</th></tr></thead><tbody>
        <tr><td><code>at_ms</code></td><td>null，提供时为正整数 Unix 毫秒</td><td>保存一次性执行时间</td></tr>
        <tr><td><code>every_seconds</code></td><td>普通 schedule 为 null，heartbeat 入口默认 300</td><td>正整数秒，与 at_ms 共用 1–9,007,199,254,740,991 的数值校验</td></tr>
        <tr><td><code>cron / timezone</code></td><td>null / UTC</td><td>五字段日历表达式与固定时区</td></tr>
        <tr><td><code>prime_cron</code></td><td>false，/cron 和日历 heartbeat 设置 true</td><td>选择日期匹配和搜索范围规则，持久保存</td></tr>
        <tr><td><code>delivery_mode</code></td><td>普通 schedule 为 null</td><td>重复任务可指定 steer 或 follow_up，one-shot 与 loop 拒绝此字段</td></tr>
        <tr><td><code>id / status / next_at_ms</code></td><td>随机 ID / scheduled / 计算所得</td><td>daemon 维护任务身份、状态和下次领取时间</td></tr>
        <tr><td><code>run_count / last_run_at_ms / reason</code></td><td>0 / null / 空文本</td><td>daemon 保存历史次数、上次时间与状态原因</td></tr>
      </tbody></table></div>
      <p>这些记录保存在所属根的 <code>$PYLON_HOME/session-artifacts/&lt;session-id&gt;/long-tasks.json</code> 的 schedules 数组，设置成功就生效。id、status、next_at_ms 等结果字段由 daemon 管理，不作为创建选项手动填写。</p>
    </> },
    { title: "断开、错过触发与进程重启", body: <>
      <Figure n={2} width={720} height={226} label="定时任务的领取、完成和中断恢复" caption="磁盘记录区分尚未领取的到期任务与已经开始的任务。重启后，已经领取的任务暂停等待检查。">
        <Box x={16} y={40} width={204} name="scheduled" detail="next_at_ms 保存到期时间" />
        <Box x={258} y={40} width={204} name="running" detail="next_at_ms = null" active />
        <Box x={500} y={40} width={204} name="scheduled" detail="结束后计算下一次时间" />
        <path d="M220 71 H256 M462 71 H498 M360 102 V118 M360 142 V151" className="d-line" />
        <text x="360" y="136" textAnchor="middle" className="d-label">领取后进程停止</text>
        <Box x={258} y={152} width={204} name="paused" detail="检查结果后显式 resume" />
      </Figure>
      <p>一个周五到期、尚未领取的任务，在周一重新启动 daemon 后仍只有一条过期 next_at_ms。它会在会话空闲时运行一次，随后从实际结束时间计算下次触发，停机期间的每个间隔不会逐次补跑。调度保存在本机进程中，电脑休眠或 daemon 关闭期间无法执行。</p>
      <p><code>restore</code> 查找存在 long-tasks.json 的会话。<code>restoreSession</code> 看到 goal 的 token_baseline 尚未清空，会结算已有用量并暂停活动目标。看到 schedule 为 running，也会暂停并记录中断原因。普通 scheduled 记录保持排期，暂停任务需 <code>/goal resume</code> 或 <code>/schedule resume ID</code> 显式恢复。</p>
      <p>long-tasks.json 保存目标、schedules 和可能存在的 quota 等待状态，修改采用 0600 权限的原子写。单次 autonomous 没有对应的任务恢复入口。Factory 的 checkpoint、RLM 子任务对话与长任务记录分别持久化，恢复方式见多 Agent 与 Factory 工作流。</p>
      <p>实现入口可沿 <code>zig/clients/cli/tasks.zig</code>、<code>tasks_parser.zig</code>、<code>zig/clients/tui/heartbeat_commands.zig</code>、<code>zig/daemon/dispatch_long_tasks.zig</code> 追到 <code>long_tasks.zig</code>。Python 操作经 <code>tasks.py</code> 和 <code>task_sdk.zig</code> 进入相同状态文件。现有验证用例集中于 <code>tests/long_tasks.test.ts</code>、<code>tests/autonomous.test.ts</code>、<code>tests/heartbeat_controls.test.ts</code> 与 <code>tests/cron_rpc.test.ts</code>。</p>
    </> },
  ],
  files: [
    "zig/engine/agent/long_tasks.zig", "zig/engine/agent/loop.zig", "zig/engine/agent/quality_gate.zig",
    "zig/engine/agent/autonomous.zig", "zig/engine/agent/autonomous_snapshot.zig", "zig/core/protocol/autonomous.zig",
    "zig/engine/agent/cron.zig", "zig/engine/agent/task_sdk.zig", "python/ptc_worker/sdk/tasks.py",
    "zig/clients/cli/tasks.zig", "zig/clients/cli/tasks_parser.zig", "zig/clients/cli/autonomous.zig",
    "zig/clients/tui/heartbeat_commands.zig", "zig/clients/tui/heartbeat_view.zig", "zig/clients/tui/state/autonomous.zig",
    "docs/autonomous.md", "docs/heartbeat.md", "tests/long_tasks.test.ts", "tests/heartbeat_controls.test.ts",
  ],
}
