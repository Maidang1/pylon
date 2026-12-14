import { Arrows, Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box, Sequence } from "../figures/workflows"

export const factory: Workflow = {
  slug: "factory",
  title: "子 Agent 协作与可恢复的 Factory",
  summary: "用 RLM 派发、观察和续问子任务，通过 inbox 与 board 交换进度。把重复流程写成有类型端口的 machine，再选择前台运行或后台 driver，查看分支、预算、输出和恢复记录。",
  sections: [
    { title: "派发一个有明确交付条件的子任务", body: <>
      <Example>{`child = await rlm.spawn(
    "检查会话导出的边界情况", name="export-review",
    owned_paths=[],
    contract="报告包含文件路径、问题和复现条件",
    constraints=["先阅读实现和已有测试"],
    success_criteria=["覆盖空会话与多行文本"],
)
await rlm.send(child, "同时检查 Markdown 转义")
result = await rlm.wait(child)
print(result["status"], result["ok"], result["result"])`}</Example>
      <p><code>rlm.spawn</code> 在当前会话下创建子会话，默认 background=True，返回包含 id、name、session_id 的 handle。设为 False 会等待结果。task 与 prompt 是同义入口，必须恰好提供一个。name 可省略，默认使用 worker 加序号，显式名称用于后续寻址。每个子会话有自己的模型历史、Python 内核和生命周期。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>参数</th><th>默认行为</th><th>作用</th></tr></thead><tbody>
        <tr><td><code>agent</code></td><td>无指定角色</td><td>选择发现到的 Agent 定义或 continual harness 子角色</td></tr>
        <tr><td><code>model</code></td><td>依次取显式值、Agent 定义值、subagent_model、会话有效模型</td><td>带 provider 前缀的选择器须属于当前 provider，并按目录检查可用性</td></tr>
        <tr><td><code>thinking</code></td><td>当前模型配置</td><td>default、none、minimal、low、medium、high、xhigh、max、ultra，off 转为 none，另检查 provider 和模型支持</td></tr>
        <tr><td><code>subagent_effort</code></td><td>继承并按深度降低</td><td>off、low、medium、high，影响后续委派指引</td></tr>
        <tr><td><code>contract</code></td><td>无</td><td>说明交付接口，必须为非空文本</td></tr>
        <tr><td><code>constraints</code>、<code>success_criteria</code></td><td>无</td><td>字符串列表，随子任务提示提供约束和验收标准</td></tr>
        <tr><td><code>owned_paths</code></td><td>继承父任务范围，无范围的父任务保持未限定</td><td>工作区相对文件或目录，[] 禁止 SDK 写入，. 表示工作区</td></tr>
        <tr><td><code>verify</code></td><td>无</td><td>子任务结束后，由宿主独立运行的 shell 验收命令</td></tr>
      </tbody></table></div>
      <p>字段由 <code>python/ptc_worker/sdk/rlm.py</code> 送到 <code>zig/engine/agent/rlm/scheduler.zig</code>，<code>delegation.zig</code> 解析交付要求和写入范围，<code>child_options.zig</code> 解析模型设置。嵌套子任务可以收窄 owned_paths。SDK 文件写入同时检查原始路径和符号链接的真实位置，拒绝绝对路径、父目录跳转和受保护 Git 路径。直接 Python I/O、shell 和外部工具仍由会话沙箱约束，owned_paths 不覆盖这些写入通道。全站设置入口见<a href="#tech/configuration">配置字典</a>。</p>
      <p>使用 verify 时，应检查 <code>ok</code>、<code>accepted</code> 和 <code>verification.passed</code>。模型正常结束后 status 可以为 done，而验收仍为 false。宿主默认给验收 120 秒，每个输出流最多保留 4096 字节。命令被拒绝或执行不可用时记录 verification.error。读结果不会重跑验收，续问完成后会再验收，失败后没有自动修复回合。</p>
      <Example>{`worker = await rlm.spawn(
    "修复 widgets/formatter.py 的空输入处理",
    name="formatter", owned_paths=["widgets/formatter.py"],
    verify="python3 -m unittest tests.test_formatter",
)
result = await rlm.wait(worker)
print(result["ok"], result.get("verification"))`}</Example>
    </> },
    { title: "深度、并发和预算各自控制什么", body: <>
      <Example>{`/rlm-max-depth
/rlm-max-depth 3
/rlm-max-depth 3 --global

pylon-agent --subagent-effort medium
pylon-agent exec --subagent-effort high --jsonl "审查 CLI 和 daemon 的实现"`}</Example>
      <p>根会话深度为 0，默认绝对深度上限为 2，允许子任务继续创建孙任务。<code>/rlm-max-depth</code> 接受 0 到 4,294,967,295，0 阻止当前会话继续派生。设置立即影响准入，已有子会话保留创建时继承的上限。会话 journal 保存 chat 设置，<code>--global</code> 另将 <code>rlm_max_depth</code> 写入 <code>$PYLON_HOME/config.json</code>。全局保存失败时，本会话已保存的设置仍生效。</p>
      <Example>{`{"rlm_max_depth":3}`}</Example>
      <p>根会话创建时先读全局默认，再读 daemon 环境中的正整数 <code>RLM_MAX_DEPTH</code>，最后使用 2。恢复时优先本会话 journal 的显式设置，子会话使用其继承记录。环境变量 0 或无效值被忽略。JSON 是配置文件片段，应合并进已有 config.json。</p>
      <p><code>subagent_effort</code> 默认未设置，只添加委派指引。off 建议直接工作，low 建议一至两个独立任务，medium 建议并行独立任务，high 建议较早拆成二至四个子任务。子任务逐级降档，high 根会话的后代依次为 medium、low、off。启动偏好保存在根 journal，恢复已有会话时不能重新传启动选项。</p>
      <div className="table-scroll"><table className="data"><thead><tr><th>限制</th><th>默认与范围</th><th>实际检查位置</th></tr></thead><tbody>
        <tr><td>RLM 运行槽位</td><td>daemon 全局固定 4</td><td>scheduler.zig 的 MAX_PARALLEL_SUBAGENTS</td></tr>
        <tr><td><code>spawn_many.max_concurrency</code></td><td>8，正整数</td><td>Python 同时提交 spawn 请求的数量</td></tr>
        <tr><td>写入范围冲突</td><td>对有范围的同父子任务启用</td><td>路径重叠的兄弟任务依次运行，包含验收阶段</td></tr>
        <tr><td>Factory max_parallel</td><td>8，1–64</td><td>一张图内 agent、Python call 与 resident 的并发占位</td></tr>
        <tr><td>token 和时长</td><td>spawn 无单独预算字段</td><td>持续目标、自治 prompt 与 Factory 分别使用各自限制</td></tr>
      </tbody></table></div>
      <p>嵌套子任务在 wait、gather 或有等待时间的 collect 中阻塞时，<code>yieldSlotLocked</code> 释放其运行槽位，返回前重新获取，让孙任务有机会执行。等待因自己持有的路径而排队的兄弟任务会返回 <code>CannotWaitOnConflictingSibling</code>。父任务应协调这些有依赖的写入。提高深度或 Factory 并发都不会增加四个 daemon 子任务槽位。</p>
    </> },
    { title: "批量派发、收集与子任务恢复", body: <>
      <Example>{`pending = await rlm.spawn_many([
    {"name":"source", "task":"检查导出实现", "owned_paths":[]},
    {"name":"tests", "prompt":"检查导出测试的遗漏", "owned_paths":[]},
], max_concurrency=2)
while pending:
    rows = await rlm.collect(pending, timeout_ms=5000, wait_any=True)
    for row in rows:
        if row["settled"]:
            print(row["name"], row["status"], row["ok"], row["result"])
    pending = [row["id"] for row in rows if not row["settled"]]

retained = await rlm.list_subagents()
print(await rlm.collect(targets=None))`}</Example>
      <p>spawn_many 先校验完整非空列表，要求每项有唯一非空 name，再限制并行提交数。提交出错会停止继续提交，已经准入的子任务可继续收集。<code>gather</code> 接受字符串或 spawn 字段字典，等待所有结果并按输入顺序返回。它也会串行化重叠的兄弟写入范围。</p>
      <p><code>collect</code> 默认 timeout_ms=0、wait_any=False，立即返回当前选择的快照。正整数毫秒等待全部任务，wait_any=True 等到任意任务结束，仍返回完整选择。已结束任务也满足等待条件，下一轮应从 pending 中移除。queued 和 running 的 settled 为 false，done、failed、killed 为 true。duration_ms 包含排队和验收，token 统计来自该子会话跨轮累计报告。</p>
      <p>不带参数的 collect 查询内存中直接子任务，<code>collect([])</code> 返回空列表。<code>collect(targets=None)</code> 或 targets=[] 会先查 list_subagents，包含重启后保留的直接子任务。handle 同时支持字典与属性访问，属性 status 将 failed 映射为 error、killed 映射为 cancelled，原始字典 status 保留原生值。</p>
      <p><code>RlmScheduler.runSubagent</code> 在每轮后停止子 Python 内核。发给 done 子任务的新消息会沿用会话历史、写入范围和验收要求，重新排队并清空旧 result。Python 局部变量需重新建立。<code>agent-route.json</code> 保存原始委派与模型设置，重启后的显式续问可据此恢复已完成子任务。failed、killed、被删除的任务、缺少授权记录的旧会话和重启后的 Factory 子任务不能以这条路径重新激活。中断中的子任务也不会自动重放。</p>
      <p><code>await rlm.delete_subagent(handle)</code> 退役直接子任务并取消其子树，根 artifacts 的 <code>retired-subagents.json</code> 保存结果，重复删除可返回原记录。历史 journal 和用量仍保留。<code>/rlm</code> 查看活动任务，<code>/sessions</code> 可进入子会话或发续问，<code>/context</code> 查看会话树用量。</p>
    </> },
    { title: "消息、只读观察与团队隔离", body: <>
      <Example>{`roster = await agent_observe.list_agents()
print(roster)
workers = await rlm.list_subagents()
if workers:
    target = workers[0]
    print(await agent_observe.recent_messages(target["session_id"], limit=4, max_chars=400))
    receipt = await agent_message.send(
        "请补充空输入用例的证据",
        receiver_role="child", receiver_name=target["session_name"],
    )
    print(receipt)
print(await rlm.inbox.count())
print(await rlm.inbox.read(inbox_class="agent-message"))`}</Example>
      <p>观察接口返回当前会话、父、兄弟和直接子任务。recent_messages 默认最多 8 条、每条 800 字符，可设 1–50 条和 80–2000 字符。读取不会唤醒目标。<code>rlm.session.messages(start=-10, limit=10, role="*")</code> 读取当前分支消息，agent 参数可选择家庭成员。子任务可以用 <code>rlm.progress_note</code> 更新最多 512 个 UTF-16 单位的进度，回执包含 accepted 和可能的 retry_after_ms。</p>
      <p><code>agent_message.send</code> 通过 receiver_role 和 receiver_name 选择 parent、sibling 或 child，给 parent 发信省略名字。<code>send("all", message)</code> 广播给这个家庭的成员并返回逐个回执。忙碌子任务在完整模型步骤之间读取 steering 消息，空闲子任务沿用原会话唤醒。该入口每位调用者初始允许突发三次投递，每秒补充一次，目标待处理消息达到 20 条会拒绝新增。<code>rlm.send</code> 给子任务的消息沿 FIFO follow-up 队列执行，给根会话的消息进入 inbox。</p>
      <p>任务 handle 在根会话树内解析，观察和管理操作检查家庭或直接所有权。根会话可以显式调用 <code>rlm.agents(include_external=True)</code> 查同一规范化工作区的其他根会话，再向返回的 session 地址发送消息。子任务没有这项外部联系能力，board 提及也留在本树内。独立根会话分别拥有 inbox、board 和 runtime Factory registry。</p>
      <Example>{`# peers 返回后，由调用方明确选择要联系的根会话
peers = await rlm.agents(include_external=True)
print([p for p in peers if p["relationship"] == "external"])
# 将 SESSION_ID 替换成上一步选定的 session_id
receipt = await rlm.send("session:SESSION_ID", "请检查导出接口", delivery_mode="follow_up")

# 对应的本机 CLI
# pylon-agent send --from Planner "Review desk" --follow-up --json --message "检查导出接口"`}</Example>
      <p>消息去除首尾空白后最多 16,384 字符。外部根消息连同待唤醒状态原子写入接收方 <code>session-artifacts/&lt;id&gt;/inbox.json</code>。默认 steer 在模型步骤边界加入通知，follow_up 等当前回合结束。消息正文以感叹号开头也作为文本处理。回执里的 queued、delivered 描述投递，实际完成情况仍需查结果。</p>
      <p><code>inbox.count()</code> 不消费消息，返回 count、oldest_arrived_at_ms 和 classes。<code>inbox.read</code> 按 sender、inbox_class、since_ms、before_ms 联合筛选并消费匹配消息，时间区间为左闭右开。裸 <code>await rlm.inbox()</code> 消费全部并只返回发送会话与正文。重启会重试持久根 inbox 的待唤醒通知，接收后到本地确认前崩溃可能重复通知，原消息 ID 保持不变。</p>
    </> },
    { title: "board 保存协作进度、租约与投票", body: <>
      <Example>{`lease = await rlm.board.claim("review/export", ttl_s=300, note="检查导出")
if lease["acquired"]:
    try:
        await rlm.board.post("review", "导出检查已完成", key="export", metadata={"files":["export.py"]})
    finally:
        await rlm.board.release("review/export")
page = await rlm.board.read(topic="review", since_seq=0, limit=100)
print(page)
await rlm.board.vote("ready", "yes", rationale="验收已通过")
print(await rlm.board.tally("ready", quorum=2))`}</Example>
      <p>一棵根会话树共享 <code>swarm-board.json</code>。<code>board.zig</code> 在根 board mutex 内加载、修改和原子替换文件。post 的 topic 与 message 必填，同一个 topic、key 会替换旧内容并分配新 seq，未传 metadata 时保留旧 metadata。读取按 seq 从旧到新，since_seq 默认 0，limit 默认 100、范围 1–500。翻页用本页最后一条 post 的 seq，latest_seq 表示整个 board 的最新位置。</p>
      <p>board 最多保留 2000 条 post，文本字段与序列化 metadata 的上限分别为 16 KiB。claim 的 ttl_s 默认 300，允许大于 0 且最多 2,592,000 秒。同一会话可续租，读取会清理过期租约。只有持有仍有效租约的会话能 release。调用方必须先检查 acquired。vote 每个会话对每个 proposal 保存一票，后续调用更新该票。quorum 为可选正整数，平票或空投票没有 leader。</p>
      <p>正文中的 <code>@tests</code> 可通知当前会话的子任务或兄弟任务，根会话可通知直接子任务。每次提交最多处理 16 个不同提及，每个作者每滚动一分钟最多触发 32 次自动唤醒。回执逐项记录 woken、queued、not_found、ambiguous 等状态。通知失败时帖子仍保存，重读旧帖子不重发通知。租约、帖子与投票用于协作，工作区文件写入仍使用前述范围与权限规则。</p>
    </> },
    { title: "从 machine 库选择可复用的流程", body: <>
      <Example>{`pylon-agent factory list --json
pylon-agent factory validate builder
pylon-agent factory export builder --out ./builder.md
pylon-agent factory import ./builder.md --json
pylon-agent factory convert review-sweep --out ./review-sweep-local
pylon-agent factory compile ./review-sweep-local`}</Example>
      <p><code>MachineLibrary</code> 按项目 <code>.pylon/machines</code>、内置库、个人 <code>$PYLON_HOME/machines</code> 的顺序查找。内置库打包 builder、review-sweep、pr-manager，内容在 <code>factory_seeds.py</code>。<code>PYLON_MACHINES_DIR</code> 替换内置库这一层，<code>builtin:builder</code> 明确选择打包副本。显式目录、manifest 路径或 Python Path 可以指定特定副本。</p>
      <p>每层只扫描直接子目录，含 machine.toml 的目录先按目录名占用名称，只有 MACHINE.md 的目录按文件声明名发现。坏目录仍占用其名称并产生 warning。list 返回 name、description、version、author、source、path、kind 和 required_params。它读取声明和模板，离线操作不会启动 daemon 或导入项目 Python 模块。</p>
      <p>import 校验 UTF-8 的单文件 MACHINE.md 后写入个人库，export 将单文件副本导出到新路径。两者拒绝覆盖已有文件，目录机器需要连同提示和代码复制。convert 将可转换的 v1 文件写入新的目录，再校验生成结果。带 guard、多个独立 join、harness 引用、导入式 Python 调用或已绑定参数的机器可能需要人工适配，转换器会列出阻碍原因。</p>
      <p>单文件格式以 frontmatter 开始，name 和 description 必填，version 与 author 可选。description 最多 1024 字符且只有一行，含冒号的值需引号包围。正文必须恰好包含一个 machine-spec JSON 代码块。下面内容可保存为 status/MACHINE.md，再执行 <code>pylon-agent factory validate ./status/MACHINE.md</code>。</p>
      <Example>{"---\nname: status\ndescription: 汇总当前工作区的改动\n---\n```machine-spec\n{\"nodes\":[{\"id\":\"report\",\"subagent\":{\"prompt\":\"读取当前工作区的变更并给出摘要。\"},\"outputs\":[{\"name\":\"summary\",\"type\":\"text\"}]}]}\n```"}</Example>
      <Example>{`info = rlm.factory.describe("builder")
print(info)
plan = rlm.factory.validate("builder")
print(plan["limits"])
# describe、validate、compile 均为同步离线检查`}</Example>
      <p>describe 返回参数声明、保留占位符的 spec 预览以及 files、state_files，预览不包含实际参数值。compile 才做绑定，输出执行用 JSON。CLI 通过 <code>python/ptc_worker/factory_validate.py</code> 的隔离 Python 入口完成这些操作。</p>
    </> },
    { title: "写一份可直接校验的 typed machine", body: <>
      <p>下面命令在当前工作区创建 review 目录和完整的两节点示例。locate 交付路径列表，review 读取这些路径后返回审查意见。</p>
      <Example>{`mkdir -p review/prompts
cat > review/machine.toml <<'TOML'
format = 1
name = "review"
version = 1
description = "定位文件并审查"

[params]
topic = { type = "text", description = "需要审查的功能" }

[run]
budget = "5m"
max_parallel = 2
max_children = 2
max_transitions = 1

[states.locate]
entry = true
agent = { prompt = "prompts/locate.md" }
outputs = { paths = "list[text]" }
next = "review"

[states.review]
agent = { prompt = "prompts/review.md" }
inputs = { paths = "locate.paths" }
TOML
cat > review/prompts/locate.md <<'MD'
查找 {{topic}} 的实现，把工作区相对路径放入列表 paths。
完成前调用 await rlm.factory.emit(paths=paths)。
MD
cat > review/prompts/review.md <<'MD'
审查 {{topic}} 的这些文件 {{paths}}，报告路径、问题和依据。
MD
pylon-agent factory validate ./review --params '{"topic":"会话导出"}' --json
pylon-agent factory compile ./review --param topic=会话导出
pylon-agent factory run ./review --params '{"topic":"会话导出"}' --json`}</Example>
      <div className="table-scroll"><table className="data"><thead><tr><th>声明</th><th>默认与范围</th><th>读取时机</th></tr></thead><tbody>
        <tr><td>format、name、version、description</td><td>必填，format=1，version 为正整数，名称最多 64 个小写字母、数字或连字符</td><td>加载 machine.toml 时校验</td></tr>
        <tr><td>params</td><td>默认空，每项有 type，可附 default、description</td><td>无 default 的参数在启动绑定时必填，未知参数报错</td></tr>
        <tr><td>states</td><td>1–1024 个，entry 默认 false</td><td>至少一个入口，所有节点必须可从入口到达</td></tr>
        <tr><td>agent.prompt、agent.name</td><td>prompt 必填，name 默认节点 ID、最多 64 字符</td><td>读取机器目录内非空 Markdown，拼入可选 prompts/_context.md</td></tr>
        <tr><td>inputs、outputs</td><td>默认空</td><td>加载时检查端口名与类型，进入节点时绑定上游值</td></tr>
        <tr><td>next、join</td><td>默认无后继和 join</td><td>next 可为单 ID 或列表，目录 join 至少两个成员并匹配入边</td></tr>
      </tbody></table></div>
      <p>类型支持 text、int、float、bool、json、file、enum(a,b)、list[T] 和 <code>[types.name]</code> 记录。记录字段末尾的问号表示可省略，提供显式 null 会报错。输出端口和列表元素必须有值，json 端口顶层 null 也会被 typed emit 拒绝，JSON 文档内部仍可有 null。布尔值不会当作 int 接受，JSON 数据需能无损序列化且不能有 NaN。</p>
      <p>目录提示使用双花括号占位符，替换执行一遍。未放入提示模板的输入会附加到提示尾部，子任务还能调用 <code>await rlm.factory.inputs()</code> 读取原类型。<code>inputs = &#123; local = "node.port?" &#125;</code> 表示可选绑定，缺失给 None，自引用和 entry 输入必须可选。compile 的 <code>--param name=@file</code> 从工作区读取完整 UTF-8 值，text 和 file 保留文本，其余类型解析 JSON，enum 也允许裸词。</p>
    </> },
    { title: "角色、rubric 和 Python 节点", body: <>
      <p>目录机器的 <code>[roles]</code> 共享 model 与可选 thinking。agent.model 与 agent.role 互斥，状态的 agent.thinking 覆盖角色默认。省略时使用普通子任务模型设置。角色名和模型值在加载及派发时校验，运行中不会重新读取角色配置。</p>
      <Example>{`# 加入 machine.toml，模型值需替换成当前配置可用的模型
[roles.judge]
model = "YOUR_MODEL_ID"
thinking = "high"

# 将已有 review 状态中的 agent 替换为这一项
# agent = { prompt = "prompts/review.md", role = "judge", thinking = "low", rubric = "quality.toml" }`}</Example>
      <p>将 rubric 单独保存到机器目录中的 quality.toml。</p>
      <Example>{`[[rule]]
id = "tests.coverage"
check = "是否覆盖 {{topic}} 的空输入边界"
default = "major"`}</Example>
      <p>rubric 至少一条 rule，id 为唯一的小写分段名称，check 支持该状态的参数与输入占位符，default 必须为 blocker、major、minor 或 nit。加载顺序为共享 context、状态 prompt、rubric，再加输出和未放置输入的说明。rubric 给模型提供评价要求，实际 gate 与 verify 另行配置。</p>
      <p>Python 节点适合确定性的转换或路由。以下完整示例执行两次 choose 后进入报告节点，首次可选输入为 None。</p>
      <Example>{`mkdir -p iterate
cat > iterate/machine.toml <<'TOML'
format = 1
name = "iterate"
version = 1
description = "计算两次后报告"

[types.decision]
again = "bool"
note = "text?"

[states.choose]
entry = true
kind = "python"
run = "step.py:choose"
max_entries = 3
budget = "10s"
retries = 1
inputs = { before = "choose.count?" }
outputs = { count = "int", decision = "decision" }
route = { on = "decision.again", true = "choose", false = "report" }

[states.report]
agent = { prompt = "report.md" }
inputs = { count = "choose.count" }
TOML
cat > iterate/step.py <<'PY'
async def choose(inputs):
    n = (inputs["before"] or 0) + 1
    return {"count": n, "decision": {"again": n < 2}}
PY
cat > iterate/report.md <<'MD'
报告最终计数 {{count}}。
MD
pylon-agent factory validate ./iterate --json`}</Example>
      <p><code>check_python</code> 只解析 AST，确认相对 .py 文件存在指定的顶层同步或 async 函数。运行时 <code>factory_python.call_python</code> 先走 sh.start 审批，再启动新隔离解释器。每次尝试都重新导入模块，函数接收 params 与 inputs 合并后的字典，并返回声明端口字典，进出通过 JSON。打印转到 stderr，失败报告保留诊断尾部。节点没有 REPL 的现成 rlm 对象，导入的代码仍需遵守当前工作区权限。</p>
      <p>Python 节点不能声明 agent、foreach 或 file 输出。单次超时依次取状态 budget、整图 budget、60 秒默认值。运行节点会执行项目代码，CLI 的待审批操作在 stdin 和 stderr 均为终端时逐项询问，输入 y 或 yes 放行，任意一路重定向时拒绝待审批操作。</p>
    </> },
    { title: "条件、join 与 foreach 如何推进", body: <>
      <Figure n={1} width={720} height={230} label="两个入口完成当前批次后才能触发 review join" caption="join 记录每个来源的 entries_used 组合。同一组合只触发一次，回入产生的新组合可以再次触发。">
        <Arrows id="factory-join" />
        <Box x={22} y={22} width={202} name="source · done" detail="paths 已交付" active />
        <Box x={22} y={145} width={202} name="tests · active" detail="当前 entry 尚未结束" />
        <path d="M224 53 H325 V112 H460" className="d-line" markerEnd="url(#factory-join-ink)" />
        <path d="M224 176 H325 V112" className="d-line-muted d-dash" />
        <Box x={465} y={81} width={230} name="review · pending" detail="join = [source, tests]" />
        <text x="365" y="99" className="d-label">等待成员结束</text>
      </Figure>
      <p><code>factory_machine.dependencies</code> 检查可达性、输入端口和入边。运行中的 <code>FactoryGraph</code> 保存 queue、pending_edges、bindings、states 和 joins。<code>enter</code> 读取输入并消耗转移预算，<code>admit</code> 启动 agent 或 Python 调用，<code>poll</code> 最多等待 250 毫秒再收集结果，<code>settle</code> 根据输出选择后继。受影响的行和事件一起进入 checkpoint。</p>
      <p>目录 route 对必需的 bool、enum 或记录中必需的 bool／enum 字段分支，必须列出所有取值，与 next 互斥。route 不能直接指向 join，也不能判断 foreach 聚合输出。max_entries 默认 1，范围 1–1,000,000，决定一个节点最多进入几次，达到后记录 blocked。需要循环的每个状态都应显式设置上限。</p>
      <p>目录 join 必须与实际 next 入边相符。v1 与 inline machine 的 transitions 可以把多个独立 join 指向同一状态，每个 join 各自等待来源，重复声明也各自计数。queue 和 join 的来源代数组合随 checkpoint 保存，恢复时继续未完成的到达。目标能否再次执行仍由 max_entries 限制。</p>
      <Example>{`# 在 review 示例中替换 states.review
[states.review]
agent = { prompt = "prompts/review.md" }
inputs = { path = "locate.paths" }
foreach = { over = "path", max = 8 }
outputs = { finding = "json" }
next = "summary"

[states.summary]
agent = { prompt = "prompts/summary.md" }
inputs = { findings = "review.finding" }`}</Example>
      <p>使用这段变体时，还需把 max_children 调到至少 10、max_transitions 调到至少 2，并替换 review 提示、补充 summary 提示。</p>
      <Example>{`cat > review/prompts/review.md <<'MD'
审查 {{topic}} 中的文件 {{path}}。将问题存为 issues 列表，无问题时使用空列表。
path = (await rlm.factory.inputs())["path"]
完成前调用 await rlm.factory.emit(finding={"path": path, "issues": issues})。
MD
cat > review/prompts/summary.md <<'MD'
按文件顺序汇总这些审查结果 {{findings}}。
MD`}</Example>
      <p>over 必须指向本节点一个已绑定的 json 或 list[T] 输入，运行时值必须为数组。max 必填，范围 1–256，只运行前 max 项并记录 truncated。</p>
      <p>foreach 以输入顺序聚合输出。非 text 端口总是生成数组并保留嵌套层级，text 以空行连接。空输入不创建 child，非 text 聚合为 []，text 端口缺失，需要该文本的后继会绑定失败。instances 保存每项 index、status、id、session_id、result、outputs，全部成功才发布聚合端口。</p>
    </> },
    { title: "类型化输出、补交与文件副本", body: <>
      <Sequence id="factory-outputs" n={2} lanes={["FactoryGraph", "Zig scheduler", "子任务内核"]} steps={[
        [0,1,"spawn 附输入与端口声明"], [1,2,"创建 child 与 context"], [2,1,"回合完成，只给文字回答"],
        [0,1,"collect 后读取 outputs"], [0,1,"send 同一 ID 补交缺失端口"], [2,1,"emit 校验并发布值"], [1,0,"读取完整输出，允许后继进入"],
      ]} caption="一次补交沿用原 child ID，已经接受的端口值留在 daemon 中。再次缺失会按 failure_policy 处理。" />
      <p><code>FactorySDK.emit</code> 读取当前 child 的声明，<code>checked_outputs</code> 一次校验本次传入的所有字段，再发布到 daemon。单个字段无效会拒绝整个调用，之前接受的值继续保留。多次 emit 同一端口采用最后的值，返回 accepted 与 missing。最终自然语言回答保存在 result，typed 输出通过端口传给后继。</p>
      <p>child 结束后缺少输出，<code>FactoryGraph.agent_result</code> 只向同一 child 请求一次补交，managed run 记录 repair_requested 和成功后的 repaired。第二次仍缺失就记录 missing_output，不自动启动替代 writer，即使配置了 retries。一次提醒不消耗新的 max_children 名额，子会话新的 Python 内核仍需重新取得局部数据。</p>
      <Example>{`# 在 agent 状态声明 outputs = { report = "file", count = "int" }
from pathlib import Path
receipt = await rlm.factory.emit(report=Path("out/report.pdf"))
print(receipt["missing"])
await rlm.factory.emit(count=3)

# 下游声明 inputs = { source = "write.report" } 后读取副本
source = (await rlm.factory.inputs())["source"]
content = Path(source).read_bytes()`}</Example>
      <p>file 输出必须为工作区内的普通文件，相对路径基于 child 调用时目录，符号链接需解析后仍在工作区。<code>factory_files.py</code> 检查全部字段和源文件，经过宿主读取权限检查，再复制到 child 的 <code>$RLM_SESSION_DIR/factory-files/&lt;port&gt;/&lt;emit-id&gt;/</code>。daemon 一次发布这些副本的绝对路径，后续重新 emit 会创建新副本。file 参数仅传递路径字符串。Python 输出、列表和记录中的嵌套 file 端口尚未支持。</p>
      <p>没有 emit contract 的 v1 状态可从最终回答捕获 text 或命名 JSON 字段。带 contract 的 v1 状态与目录机器采用同一类型检查和补交过程。</p>
    </> },
    { title: "运行预算与失败策略", body: <>
      <div className="table-scroll"><table className="data"><thead><tr><th>字段</th><th>默认与范围</th><th>消耗与生效时机</th></tr></thead><tbody>
        <tr><td><code>run.max_parallel</code></td><td>8，1–64</td><td>agent、Python call 和 resident 共同占用图内槽位</td></tr>
        <tr><td><code>run.max_children</code></td><td>10000，1–1,000,000</td><td>每次新 agent 尝试消耗一次，Python、空 foreach 和补交不消耗</td></tr>
        <tr><td><code>run.max_transitions</code></td><td>节点数 × 10，上限 10000，范围 1–10000</td><td>进入非首次入口及回入时消耗，join 与 foreach 每次进入计一次</td></tr>
        <tr><td><code>run.budget</code></td><td>未设置</td><td>单调时钟经过时间，接受正的 d/h/m/s 组合，例如 1h30m</td></tr>
        <tr><td><code>states.ID.budget</code></td><td>未设置</td><td>每次尝试的时限，显式设置不能超过整图 budget</td></tr>
        <tr><td><code>states.ID.retries</code></td><td>0，0–10</td><td>失败实例的额外尝试数，新 agent 尝试消耗 child 预算</td></tr>
        <tr><td><code>failure_policy</code></td><td>escalate</td><td>run 默认，可由状态覆盖，另支持 fail_fast 和 continue</td></tr>
      </tbody></table></div>
      <p>目录 budget 的秒数上限为 (2^64−1) 整除 1000。v1 spec 使用正整数 budget_ms。预算在准入、等待和收集边界检查。Factory 没有独立的 token 或美元预算字段，可通过 <code>/context</code> 和运行结果查看子会话使用情况。</p>
      <p>escalate 在 managed run 中暂停，在前台返回 failed。fail_fast 停止继续准入。continue 保存失败，沿可执行的无条件边继续，剩余工作结束后仍报告失败。没有所需输出时 route 不触发。子任务失败、Python 异常和非法 Python 输出可使用 retries，权限拒绝、绑定失败和超时不会自动重试。</p>
      <p>报告中的 status 为 done、failed、paused 或 budget_exceeded 等，reason 指明原因。states 记录最新 entry，history 保留之前的进入，attempts 保留重试证据，未选中分支为 skipped。前台图结束时，active 或 may_still_be_running 的子任务可能继续运行，需用 collect 或 delete_subagent 明确处理。后台 driver 结束会退役其子树。</p>
    </> },
    { title: "前台运行与后台 driver", body: <>
      <Example>{`/factory
/factory on
/factory validate review
/factory run review --params {"topic":"会话导出"}
/factory runs
/factory status

pylon-agent factory run ./review --params '{"topic":"会话导出"}' --json
pylon-agent factory start ./review --params '{"topic":"会话导出"}' --json
pylon-agent factory runs --json
pylon-agent factory status RUN_ID --json
pylon-agent factory graph RUN_ID --json
pylon-agent factory watch RUN_ID --json
pylon-agent factory stop RUN_ID
pylon-agent factory resume RUN_ID`}</Example>
      <p>TUI 的 Factory 启动默认关闭。<code>/factory on</code> 或 picker 的 e 将偏好写入 <code>$PYLON_HOME/factory-tui.enabled</code>，立即允许 TUI 与模型启动后台运行和修改 runtime registry。存在活动 driver 时拒绝关闭。显式 CLI 启动独立于这个偏好，Python 对库路径的前台 run 也有自己的直接执行路径。</p>
      <p>picker 的 Enter 校验，x 在新根会话前台运行无必填参数的机器，b 后台启动，l 查看 runs。有参数时在 composer 中传 JSON。CLI 前台 run 创建新根会话，stderr 输出 session ID，stdout 输出报告。退出码 0 表示图完成，1 表示失败或预算停止，Ctrl-C 为 130。</p>
      <Example>{`# 在当前 Python 会话中前台等待目录机器
report = await rlm.factory.run("./review", params={"topic":"会话导出"})
print(report["status"], report["states"])

# 启用 /factory on 后，由 daemon 管理后台 driver
job = await rlm.factory.start("./review", params={"topic":"会话导出"})
run_id = job["run_id"]
view = await rlm.factory.watch(run_id, timeout=5, compact=True)
print(view["state"], view["changed"])
print(await rlm.factory.graph(run_id))`}</Example>
      <p>库名称或路径的 <code>run</code> 默认等待前台报告。字典、已注册 spec ID 的 run，以及 run_machine，都走后台 start。为库路径传 name 也会选择后台。应依据调用形式读取返回的 report 或 run_id。start 回执只表示准入成功，终态需要继续查看。</p>
      <p><code>factory_runs.zig</code> 创建独立 driver 会话，<code>FactorySDK._run_cli</code> 恢复本次 spec 和 checkpoint，再由 Python <code>FactoryGraph</code> 执行。后台记录位于 <code>$PYLON_HOME/factory-runs/&lt;run-id&gt;.json</code>，保存规范化 workspace、owner、参数、定义、私有 checkpoint、指纹、报告和事件。SDK 只管理所属根的运行，CLI 与 TUI 按工作区查看。退出客户端后 driver 继续由 daemon 管理。</p>
    </> },
    { title: "注册 inline DAG 与带条件的 machine", body: <>
      <Example>{`# 先在 TUI 启用 /factory on
entry = rlm.harness.create_factory(
    "导出审查", "先定位再审查", id="export-review",
    dag={
        "nodes":[
            {"id":"locate", "subagent":{"prompt":"定位会话导出的实现"}},
            {"id":"review", "depends_on":["locate"],
             "subagent":{"prompt":"审查会话导出的实现与测试"}},
        ],
        "run":{"max_parallel":2,"max_children":2,"budget_ms":300000},
    },
)
print(await rlm.factory.graph(entry.id))
job = await rlm.factory.run(entry.id)
print(job["run_id"])`}</Example>
      <p>create_factory 必须恰好传 dag 或 machine。dag 使用 nodes，depends_on 与输入 source 共同构建依赖，经过 TopologicalSorter 检查环。machine 使用 states 与 transitions，允许有界回入与 guard。registry ID 为 1–64 个小写字母、数字和连字符，不能以连字符结尾，省略时生成 UUID。title、content 和 path 需非空，path 默认 general，metadata 默认为空 JSON 对象，version 初始为 1。</p>
      <p><code>factory_registry.zig</code> 在所属根的 <code>session-artifacts/&lt;id&gt;/factory-specs.json</code> 保存这些记录。update_factory 替换定义并递增版本，delete_factory 删除定义。start 冻结准入时的 spec，后续 registry 修改不会改变已运行的 driver。runtime spec 的参数值写在 spec.params 中，单独的 params 只用于目录机器。</p>
      <Example>{`# machine 形式的条件边片段，需要并入含相应 states 的定义
{"transitions":[
  {"from":"check","to":"report","when":{"output":"decision","path":"approved","op":"eq","value":true}},
  {"from":"check","to":"repair","when":{"output":"decision","path":"approved","op":"eq","value":false}},
  {"from":["source","tests"],"to":"review"}
]}`}</Example>
      <p>v1 端口的外层 type 仅为 text 或 json，更细的类型由 emit contract 声明。guard 使用 output、可选 JSON path、op 和 value，op 支持 eq、ne、gt、gte、lt、lte、exists、contains。数值比较需要数字，eq／ne 需要标量，contains 的 value 为非空列表。transition.on 默认且只支持 settled，join 边不能附 when。每条满足条件的边各自触发。</p>
      <p><code>subagent: "reader"</code> 可在活动根会话中按 continual harness 的 ID 再按标题查角色，<code>global:reader</code> 指向个人角色，model 与 thinking 元数据沿用子任务检查。离线 compile 保留引用，独立 CLI 运行缺少原会话 registry 时应使用 inline prompt。host watch／wait 状态尚未实现，校验会报错。</p>
    </> },
    { title: "暂停、恢复与 resident 的生命周期", body: <>
      <Example>{`await rlm.factory.interrupt(run_id, "等待人工检查输出")
# graph 中 state 变为 stopped 后再恢复
view = await rlm.factory.graph(run_id)
print(view["state"], view["reason"])
# 确认停止和工作区结果后执行
# await rlm.factory.resume(run_id)`}</Example>
      <p>stop 和 interrupt 中断 driver 及后代，interrupt 额外保存原因。终态在 driver 退出并释放子树后才暴露，stopping 时不能恢复。daemon 重启会把已中断 driver 留为 stopped，等待显式 resume，done 运行不能恢复。</p>
      <p><code>run_managed</code> 计算机器指纹，<code>factory_runs.progress</code> 将报告、checkpoint 与本批事件原子写入记录。checkpoint 保留已完成节点、各 foreach 项、join 代数、待处理边、累计运行时间和 child／transition 计数。resume 创建新 driver attempt，已接受输出可复用，未提交完成的尝试会重新执行。对外部系统的写操作需要考虑这种重复执行。</p>
      <p>目录定义、提示和声明的 Python 目标文件变化会导致指纹不符，需要恢复原文件或启动新 run。Python import 的辅助模块单独变化不在指纹覆盖内。显式恢复因预算暂停的运行时，<code>FactoryGraph.restore</code> 把那一个触发的 run 限制加入 resumed_limits，后续跳过该限制。其他预算、并发限制与每节点 max_entries 继续生效。</p>
      <p>终端 Agent 可设 <code>resident=true</code>，v1 对应 lifecycle=resident。它不能有 outputs、next、route、retries 或 foreach，默认生命周期为普通 task。resident 在准入后持续占用图内槽位，前台图可返回 handle，首次回答可能尚未就绪。调用方可在原会话内 send、collect 或 delete_subagent。</p>
      <p>后台图拥有 resident 时 driver 持续 running，直到 stop 或运行预算触发暂停。若所有并发槽位都被 resident 占据且还有工作排队，会报告停滞。恢复会按保存的输入创建新的 resident 子任务。</p>
    </> },
    { title: "查看图、文件与持久事件", body: <>
      <p><code>/factory runs</code> 打开运行列表，Enter 进入 driver，g 看图，n 看节点，e 看事件，s 后 y 停止，u 恢复，m 返回库。也可直接输入 <code>/factory graph RUN_ID</code>。图中选择节点后 Enter 查看，左右键切换 foreach 实例，f 查看模板和输出，o 打开已创建的子会话。</p>
      <p>graph 返回静态 machine、节点状态、active_nodes、最近触发 guard、usage、budget 和 report。省略 run_id 时，SDK 返回活动与暂停运行，以及最近 20 个终态运行，按启动时间排列。runs 则按新到旧列出历史。watch 的 timeout 默认 0 秒，允许非负有限数并封顶 60 秒，每 250 毫秒检查运行状态、attempt 和节点／实例形状变化。超时返回 changed=false，后台工作继续。</p>
      <p><code>factory_ledger.zig</code> 持久保留最近 500 个事件，序号跨恢复递增，常规窗口为最近 200 个。普通事件起始 recorded，捕获答案起始 arrived，已排入父会话通知的 milestone 为 shown。SDK status 将 recorded 和 arrived 标为 delivered，graph、watch 与 TUI 浏览保留原阶段。compact=True 先截取最近 40 个事件再移除答案事件，并删去 report 的输出与结果正文。</p>
      <p>Files 页面读取首次 progress 保存的模板快照，每文件最多 128 KiB、每 run 最多 1 MiB，截断有标记。目录机器可显示声明的 Python 文件、prompt 与共享 context，inline/v1 显示虚拟模板。输出值在页面中呈现为 outputs/NAME.txt 或 .json，回答为 result.md。这些名字用于查看器展示，输出里的任意路径保持文本，浏览不会执行项目代码。模板缺失的旧 run 可能没有文件视图。</p>
      <p>SDK 启动的后台 driver 退役时向所属根发送一次 factory-progress inbox 通知，忙碌父回合在模型边界接收提示，空闲根可被唤醒。CLI 与 TUI 启动不额外安排这个父回合。读取通知的方式如下。</p>
      <Example>{`messages = await rlm.inbox.read(inbox_class="factory-progress", sender=run_id)
print(messages)`}</Example>
    </> },
    { title: "用 semantic edges 追踪真实模型请求", body: <>
      <p>运行图解释任务间的依赖，semantic edges 记录模型请求间已提交的关系。原生客户端向已附着会话发送 session.semantic_edges，Prime 兼容 RPC 使用 get_semantic_edges，可附 activeSessionId。结果字段为 source_request_id、target_request_id 和 type。</p>
      <Example>{`{"type":"session.semantic_edges","payload":{}}

# pylon-agent rpc --prime --daemon 的请求
{"type":"get_semantic_edges","id":"edges-1"}`}</Example>
      <div className="table-scroll"><table className="data"><thead><tr><th>类型</th><th>记录的关系</th></tr></thead><tbody>
        <tr><td>continuation</td><td>同分支上一个完成的普通请求到后一个完成请求</td></tr>
        <tr><td>compaction_attempt</td><td>压缩前普通请求到实际提交的摘要请求</td></tr>
        <tr><td>compaction</td><td>已提交压缩的摘要请求到压缩后首个成功请求</td></tr>
        <tr><td>subagent_call</td><td>派生时的父请求到子任务首个成功请求</td></tr>
        <tr><td>subagent_return</td><td>成功返回的子任务末请求到接收返回后开始的首个成功父请求</td></tr>
        <tr><td>subagent_cancel</td><td>取消或删除时父请求到子任务末个完成的普通请求</td></tr>
      </tbody></table></div>
      <p><code>semantic_request.zig</code> 为 HTTP 模型调用发放 32 位小写十六进制 ID，放入 X-ACP-Model-Request-ID 和相同的 Idempotency-Key。<code>semantic_edges.zig</code> 把 start、finish、spawn、returned、cancelled 等记录写入根 journal，以 parent 指针确定分支次序。查询检查两端提交记录，去掉自环与重复三元组。</p>
      <p>失败或中断请求没有完成边，旧日志缺少 ID 时不会推测补齐。没有逐请求身份的 WebSocket 成功调用产生断点。旁路咨询、审查和自动优化不进入主推理链。查询可能合法返回空数组，读历史本身不会发起模型请求。</p>
    </> },
    { title: "内置 skills 与当前内核的 host bridge", body: <>
      <Example>{`await skills.invoke("factory")
print(rlm.factory.help())

from rlm import rlm as current_session
from rlm.board import board
print(await current_session.host_request("rlm.list_subagents"))
print(await board.read(limit=10))`}</Example>
      <p>内置 Markdown skills 通过 <code>skills.zig</code> 的 @embedFile 打包，无需先在用户目录创建文件。当前目录包含 agent-message、agent-observe、artifact、attach-image、attach-video、compact、edit、factory、goal、mcp、prime-intellect、refine、review-evidence、rlm-heartbeat、rlm-review-evidence、skill-creator 和 websearch。<code>skills.invoke</code> 加载操作指引，实际能力由 Python SDK 和 Zig host handler 执行。</p>
      <p>这些文件位于 <code>zig/engine/extensibility/harness/bundled/</code>。同名本地 skill 可以遮蔽内置项，可在 <code>/skills</code> 或 <code>pylon-agent skills --json</code> 查看来源。资源开关从个人 <code>$PYLON_HOME/resources.json</code> 与项目 <code>.pylon/resources.json</code> 读取，disabled 默认为空。下面片段在个人资源文件禁用内置 factory 指引，不改变 Factory 运行开关。</p>
      <Example>{`{"disabled":["builtin/skills/factory"]}`}</Example>
      <p>runtime 启动当前 worker 时，<code>host_bridge.install_kernel_module</code> 将当前 RlmSDK 注册为 Python 的 rlm 模块，并注册 rlm.board。导入这些模块继续使用本 cell 的身份、权限、取消令牌与 host 连接。<code>host_request</code> 为 async，<code>host_request_sync</code> 供同步函数调用，<code>emit</code> 使用当前 display 输出 MIME bundle。</p>
      <p>bridge 对部分调用做字段适配。rlm.run 的 prompt 与 kwargs 转为 rlm.spawn，collect 的 targets 转为 task_ids，inbox 的 class、sinceMs、beforeMs 转为原生字段。返回值补充 rlm_child_id、answer_text 等兼容字段。未知或不支持的操作继续由真实 host handler 报错，接口集合取决于当前 daemon。</p>
      <p>个人 Python skill 自动导入另走 <code>skill_notices.zig</code>。只有当前有效、未被遮蔽且模型可见的个人 skill，同时具备 pyproject.toml 与 <code>src/&lt;name_with_underscores&gt;/__init__.py</code>，才会发送给内核。<code>skill_modules.py</code> 按精确路径每个 kernel 导入一次，不安装依赖。模块名冲突或导入失败会展示真实错误，失败对象在调用时抛 ImportError，修复环境后需重启内核。项目 skill 与纯 Markdown skill 不会因此自动作为 Python 包导入。</p>
    </> },
    { title: "源码入口与当前支持边界", body: <>
      <p>RLM 从 <code>python/ptc_worker/sdk/rlm.py</code>、<code>agent_family.py</code>、<code>inbox.py</code>、<code>board.py</code> 进入 <code>zig/engine/agent/rlm/</code>。Factory 解析和调度集中在 <code>factory_machine.py</code>、<code>factory_spec.py</code>、<code>factory_graph.py</code>，持久 driver 在 <code>zig/engine/agent/factory_runs.zig</code>，界面在 <code>zig/clients/tui/factory_view.zig</code>、<code>factory_diagram.zig</code> 与 <code>factory_files.zig</code>。CLI 入口为 <code>zig/clients/cli/streaming_factory.zig</code> 和 <code>factory_runs.zig</code>。</p>
      <p>当前支持目录 typed graph、Python 节点、条件路由、有界循环、foreach、resident、v1 文件与会话内 spec，以及后台 checkpoint 恢复。host watch 状态、Python／嵌套 file 输出、自动恢复崩溃中的普通子任务尚未支持。已提交 checkpoint 之前的外部动作可能重做，导入辅助 Python 文件的变更未纳入机器指纹。验收结果、子任务终态、图终态和通知回执应分别查看。</p>
      <p>可核对 <code>tests/rlm_controls.test.ts</code>、<code>tests/rlm_fanin.test.ts</code>、<code>tests/rlm_messaging.test.ts</code>、<code>tests/rlm_board.test.ts</code>、<code>tests/factory_graph.test.ts</code>、<code>tests/factory_runs.test.ts</code>、<code>tests/factory_runtime.test.ts</code> 与 <code>tests/edges_worker.test.ts</code> 的具体场景。页面示例采用当前工作区的公开字段和函数。</p>
    </> },
  ],
  files: [
    "python/ptc_worker/sdk/rlm.py", "python/ptc_worker/sdk/agent_family.py", "python/ptc_worker/sdk/board.py",
    "python/ptc_worker/sdk/inbox.py", "python/ptc_worker/sdk/host_bridge.py", "python/ptc_worker/skill_modules.py",
    "python/ptc_worker/sdk/factory.py", "python/ptc_worker/sdk/factory_machine.py", "python/ptc_worker/sdk/factory_graph.py",
    "python/ptc_worker/sdk/factory_spec.py", "python/ptc_worker/sdk/factory_library.py", "python/ptc_worker/sdk/factory_runs.py",
    "python/ptc_worker/sdk/factory_runtime.py", "python/ptc_worker/sdk/factory_files.py", "python/ptc_worker/sdk/factory_python.py",
    "zig/engine/agent/rlm/scheduler.zig", "zig/engine/agent/rlm/board.zig", "zig/engine/agent/rlm/messaging.zig",
    "zig/engine/agent/factory_runs.zig", "zig/engine/agent/factory_registry.zig", "zig/engine/agent/factory_ledger.zig",
    "zig/engine/agent/semantic_edges.zig", "zig/engine/extensibility/harness/skills.zig", "zig/engine/extensibility/harness/skill_notices.zig",
    "zig/clients/tui/factory_view.zig", "zig/clients/tui/factory_files.zig", "zig/clients/cli/factory_runs.zig",
    "docs/local-factory.md", "docs/factory-library.md", "docs/factory-runtime.md", "docs/factory-runs.md",
  ],
}
