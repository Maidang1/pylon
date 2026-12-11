import { Analogy, Code, Figure, PostSection, type Post } from "../components/Blog"
import type { Chapter } from "../components/Reading"
import { CompactSearch, ContextTax, HeadTailAndTui, ModelAsymmetry, WindowFreeze } from "../figures/efficiency"

const CHAPTERS: Chapter[] = [
  { id: "e-gap", title: "同一个模型，成本差三倍" },
  { id: "e-start", title: "pylon 的起点，和剩下的四块短板" },
  { id: "e-freeze", title: "前缀缓存：冻结窗口比拼命删字更管用" },
  { id: "e-routing", title: "90/10 非对称：贵模型做判断，便宜模型跑腿" },
  { id: "e-compact", title: "压缩不失忆：留住约束，能查旧账" },
  { id: "e-tail-tui", title: "头尾截断，和放进 TUI 的仪表盘" },
  { id: "e-skip", title: "我们刻意没抄的三样东西" },
]

function Body() {
  const ch = (i: number) => CHAPTERS[i]!
  return (
    <>
      <PostSection chapter={ch(0)} index={0}>
        <p>
          很多时候大家以为 Agent 的效果完全取决于模型本身，外面的 Harness（脚手架）只是薄薄一层壳。MiniMax Code
          的技术报告（<code>@minimax/code 0.8.0</code>，2026 年 12 月）给了一个很直接的实证反例：把同一个{" "}
          <strong>M4</strong> 检查点放进八款主流编码 Harness，跑同样的 230 道任务，第一梯队六款系统的得分全挤在{" "}
          <strong>56.87%–58.18%</strong>（只差 1.31 个百分点），但单任务平均消耗的 Token 却相差{" "}
          <strong>2.3×</strong>（20.68M 对比 48.23M，八款之间差到 2.8×）。
        </p>
        <p>
          报告把原因拆成三层：<strong>Token 效率</strong>（省算力）、<strong>注意力效率</strong>（省开发者盯屏切换的心力）和{" "}
          <strong>杠杆效率</strong>（把一次性经验封装成可复用技能后在后续任务复利）。而且有一条铁律贯穿三层：
          <strong>所有省成本的机制必须在非劣效质量门禁内成立</strong>——靠偷工减料省 Token、最后逼着人去返工的 Agent，只是把账单转嫁成了人类注意力税。
        </p>
      </PostSection>

      <PostSection chapter={ch(1)} index={1}>
        <p>
          对照这份报告盘点 <code>pylon</code> 的现有设计，其实有个有趣的发现：因为 <code>pylon</code> 从第一天起就是{" "}
          <strong>PTC-first</strong>（模型只有一个 <code>python_repl</code> 工具，在持久化 Python 3.12 REPL 里写代码批量调{" "}
          <code>fs</code>、<code>edit</code>、<code>search</code>、<code>mcp</code>），报告里花很大篇幅解决的两大 Token 税——海量工具 JSON Schema 每轮重复注入，以及多步调用来回传参——<code>pylon</code> 天然就已经避开了一大半。
        </p>
        <Figure
          n={1}
          width={720}
          height={264}
          label="左边是多工具循环里每轮重读工具声明和二次方膨胀的历史；右边是 pylon 的单工具 python_repl 起点加上本次补齐的四项机制"
          caption="单工具 PTC 已经把工具声明项 D_j 压到最小；剩下真正烧钱和丢质量的，是缓存击穿、全量用主模型、压缩后失忆和粗暴截断。"
        >
          <ContextTax />
        </Figure>
        <p>但在另外四个地方，<code>pylon</code> 以前确实留着明显的短板：</p>
        <ul className="bullets">
          <li>
            <strong>前缀缓存没闭环</strong>：<code>loop.zig</code> 每一步都重新扫盘拼系统提示词，Anthropic{" "}
            <code>system</code> 和消息尾也没打 <code>cache_control</code> 断点，更没把缓存命中数记进账本；
          </li>
          <li>
            <strong>子任务全用主模型</strong>：<code>agents.zig</code> 早就解析了 <code>model:</code> 字段，却没传进子会话；压缩和子 Agent 一律用昂贵的主模型；
          </li>
          <li>
            <strong>压缩后早期细节查不回来</strong>：历史被压成摘要之后，模型再也检索不到压缩前的原话；
          </li>
          <li>
            <strong>工具输出只留头不留尾</strong>：24KB 超限后直接切掉尾巴，偏偏编译报错和 pytest 结论都在最后几行。
          </li>
        </ul>
      </PostSection>

      <PostSection chapter={ch(2)} index={2}>
        <p>
          推理服务的前缀缓存按<strong>最长字节级一致前缀</strong>匹配。只要系统提示词中间改了一个字节——比如会话中途连上了一个 MCP 服务器、切换了一次权限模式，或者开启了一个新 Skill——后面整段几十万 Token 的历史就会立刻失效，重新按未缓存输入计费。
        </p>
        <Figure
          n={2}
          width={720}
          height={292}
          label="上面展示每轮重拼系统提示词导致后面历史缓存全部失效；下面展示压缩窗口内冻结前缀，并在 system、python_repl 和最后一条可缓存消息块设置 ephemeral 断点，窗口内变更作为 developer 消息追加在尾部"
          caption="先用窗口冻结保住字节级一致，再用 Anthropic cache_control 把断点钉在系统提示、工具定义和历史末尾。"
        >
          <WindowFreeze />
        </Figure>
        <p>我们在 <code>pylon</code> 里同时做了两件事：</p>
        <ol className="numbered">
          <li>
            <strong>压缩窗口冻结</strong>（<code>zig/engine/extensibility/harness/harness.zig</code>、<code>zig/engine/session/session.zig</code>）：第一次请求组装出{" "}
            <code>instructions</code> 后，把整段前缀连同四块动态段落（权限模式、Skills 索引、Agents 索引、MCP 索引）一起冻结到当前压缩窗口结束。窗口中途发生任何变动，只在当轮作为一条{" "}
            <code>developer</code> 增量通知追加在历史末尾，绝不修改前缀。等触发压缩、撤销/重做或重开会话时再统一解冻重建。
          </li>
          <li>
            <strong>显式缓存断点与命中率落盘</strong>（<code>zig/engine/llm/anthropic.zig</code>、<code>zig/engine/llm/responses.zig</code>）：Anthropic{" "}
            Messages 请求把非空 <code>system</code>、<code>python_repl</code> 工具定义以及最后一条消息里最后一个可缓存块（跳过{" "}
            <code>thinking</code> / <code>redacted_thinking</code>）打上 <code>cache_control: ephemeral</code>；Responses API 解析{" "}
            <code>input_tokens_details.cached_tokens</code>，两者统一计入 <code>cache_read_tokens</code> 并持久化到 session journal。
          </li>
        </ol>
      </PostSection>

      <PostSection chapter={ch(3)} index={3}>
        <p>
          报告在 111 个工程与知识工作任务上验证了一个很反直觉的数字：在委派工作流里，子任务（Worker）消耗了大约{" "}
          <strong>90%</strong> 的 Token，协调主会话只占约 <strong>10%</strong>，却决定了约束理解和交付验收。把 90% 的有界执行路由到 Flash 级模型，成本直接降了{" "}
          <strong>55%–77%</strong>；可一旦反过来用弱模型做协调、强模型跑腿，94% 的 Token 反而掉回贵模型，质量还下降。
        </p>
        <Figure
          n={3}
          width={720}
          height={252}
          label="左侧主会话保持根模型，按优先级 1. 显式 model 参数、2. AgentDef.model、3. /subagent-model 向子 Agent 会话和后台压缩路由；未配置时继承主模型"
          caption="根会话守住主模型，把可委派的子会话探索和后台摘要路由给更轻的模型。"
        >
          <ModelAsymmetry />
        </Figure>
        <p>
          <code>pylon</code> 不需要单独维护一套复杂的路由策略表，只需要把原本断掉的链路接通（<code>zig/engine/runtime.zig</code>、<code>zig/engine/agent/rlm/scheduler.zig</code>、<code>zig/engine/kernel/tools.zig</code>）：
        </p>
        <Code>{`# 1. 在 TUI 里全局设置子任务与后台压缩的默认模型
/subagent-model claude-haiku-4-5   # 恢复继承主模型：/subagent-model inherit

# 2. 或在代码里为单次子任务指定模型（覆盖 agent 声明和全局默认）
await rlm.spawn("扫描 zig/ 下所有锁的获取顺序", model="claude-haiku-4-5")`}</Code>
        <p>
          路由优先级固定为四级：显式传入的 <code>model</code> 参数 &gt; agent Markdown frontmatter 里的{" "}
          <code>AgentDef.model</code> &gt; 全局配置的 <code>subagent_model</code> &gt; 继承根会话主模型。而{" "}
          <code>reviewThread</code>（代码审查）和 <code>/refine</code> 继续保留主模型，确保判断质量不降级。
        </p>
      </PostSection>

      <PostSection chapter={ch(4)} index={4}>
        <p>
          报告在 BEAM 1M 记忆评测集上踩出了一个关键结论：把自动压缩阈值提前能省下约 28% 的主请求成本，但<strong>前提是必须保留按需检索被压缩历史的能力</strong>——一旦关闭检索，得分会从 0.65 直接跌到 0.47。此外，自由文本式的连续摘要很容易把早期用户交代的约束“摘要没了”。
        </p>
        <Figure
          n={4}
          width={720}
          height={236}
          label="左侧是保留了 compaction 前后全部记录的树形 journal；右上是固定在摘要开头的 Active Constraints & User Corrections 段；右下是沿当前活跃路径跨压缩节点查找片段的 harness.search_history"
          caption="摘要里固定置顶活跃约束段，摘要丢掉的旧细节靠 harness.search_history 按需取回。"
        >
          <CompactSearch />
        </Figure>
        <p>
          好在 <code>pylon</code> 的树形会话文件（<code>.jsonl</code>）本来就是只追加不改写的：压缩只是在分支上追加一个{" "}
          <code>compaction</code> 节点，早期的原文一直躺在文件里。所以我们在 <code>zig/engine/session/messages.zig</code> 和{" "}
          <code>python/ptc_worker/sdk/harness.py</code> 补上了两步：
        </p>
        <ul className="bullets">
          <li>
            在 <code>COMPACT_INSTRUCTIONS</code> 里要求摘要必须以 <code>## Active Constraints &amp; User Corrections</code>{" "}
            开头，把所有生效约束和用户纠偏显式延续下去；
          </li>
          <li>
            新增 <code>harness.search_history(query, role=None, limit=10)</code>，沿着当前活跃分支（严格跳过已{" "}
            <code>/undo</code> 掉的旁支）跨过压缩节点做大小写不敏感的多词项检索，只回传匹配点前后约 400 字节的有效 UTF-8 片段。
          </li>
        </ul>
      </PostSection>

      <PostSection chapter={ch(5)} index={5}>
        <p>
          以前 <code>truncateToolOutput</code>（24KB 上限）的做法是直接留前 24KB、切掉后面。这在跑测试或构建时非常吃亏：前面几百行是编译参数，真正关键的{" "}
          <code>error:</code> 和最后几行汇总都在末尾，模型只能盲猜。
        </p>
        <Figure
          n={5}
          width={720}
          height={280}
          label="上方展示 24KB 工具输出与 16KB 子 Agent 结果的头尾保留窗口及中间省略提示；下方展示 TUI 状态栏里的 Cache %、sub:<model> 以及 /context 的前端输出"
          caption="保留头尾、在截断处写明取回方式，再把缓存命中率与子模型直接显示在 TUI 里。"
        >
          <HeadTailAndTui />
        </Figure>
        <p>
          现在 <code>loop.zig</code> 改成保留<strong>前 2/3 + 后 1/3</strong>（按 UTF-8 字符边界上下对齐），中间直接提示模型下一步怎么拿到完整文本——<code>python_repl</code> 里读{" "}
          <code>_last_overflow_output</code>，shell 输出用 <code>head/tail/rg</code> 重跑；超过 16KB 的子 Agent 返回值（<code>zig/engine/agent/rlm/scheduler.zig</code>）也采用同样的头尾预览，并提示调用{" "}
          <code>rlm.messages(task_id=...)</code> 拉取完整记录。
        </p>
        <p>
          最后，为了防止这些优化变成黑盒，TUI 状态栏现在会在有数据上报时显示 <code>Cache XX%</code>（≥70% 绿、≥30% 黄）和当前{" "}
          <code>sub:&lt;model&gt;</code>，<code>/context</code> 会展开输入/缓存读取/输出分项与前缀冻结状态（<code>prefix: frozen</code>），<code>/rlm</code> 子 Agent 树也会标出每个子任务实际使用的模型。
        </p>
      </PostSection>

      <PostSection chapter={ch(6)} index={6}>
        <p>
          照着论文或别人家的源码改代码时，知道“不抄什么”和“抄什么”一样重要。结合 <code>pylon</code> 本地单用户编码 Agent 的定位，我们刻意跳过了报告里的三类重型设计：
        </p>
        <div className="table-scroll">
          <table className="data">
            <thead>
              <tr>
                <th>报告机制</th>
                <th>为什么不照搬</th>
                <th>pylon 的选择</th>
              </tr>
            </thead>
            <tbody>
              <tr>
                <td>常驻无工具协调器（Bunny）</td>
                <td>单任务（K=1）和紧耦合编码里多一层协调器纯属额外轮次和前缀税（报告自身也建议此类任务用单会话）</td>
                <td>保留根会话直连 + <code>rlm.spawn / gather</code> 按需派发</td>
              </tr>
              <tr>
                <td>延迟工具参数类型修复垫片</td>
                <td>报告第 6.4 节已证实：前沿模型的调用错误率已收敛到 0.3%–0.4%，垫片价值已被模型自身吸收</td>
                <td>保持直接严格校验，不堆防御性转换</td>
              </tr>
              <tr>
                <td>Mini Apps 宿主与插件市场</td>
                <td>引入独立 Webview/Node 后端分发体系会大幅增加本地 CLI/daemon 复杂度</td>
                <td>维持轻量 <code>SKILL.md</code> 与 <code>.mcp.json</code> 索引上限机制</td>
              </tr>
            </tbody>
          </table>
        </div>
        <Analogy>
          <p>
            效率工程和做性能调优一样：先把每次请求都会重复买单的“缓存漏洞”和“全员贵模型”堵住，再给压缩和截断留一条能查回原话的后路，最后把关键数字摆在状态栏上——不需要为了追求纸面上的完备，把一个本地编程工具改造成重型平台。
          </p>
        </Analogy>
      </PostSection>
    </>
  )
}

export const efficiencyPost: Post = {
  slug: "efficiency",
  topic: "Harness 效率",
  title: "把 MiniMax Code 技术报告里真正有用的四件事放进 pylon",
  summary:
    "读完 MiniMax Code（@minimax/code 0.8.0）关于三层 Agent 效率的技术报告后，我们在 pylon 里落地了四项高性价比改动：前缀缓存断点与压缩窗口冻结、90/10 子模型路由、约束置顶压缩加历史检索，以及头尾截断与 TUI 效率仪表盘。",
  minutes: 10,
  figures: 5,
  chapters: CHAPTERS,
  tldr: [
    "单个压缩窗口内冻结系统提示词并用 Anthropic cache_control 钉住断点，窗口中途变更改发尾部 developer 通知，并在 TUI 状态栏实时显示 Cache 命中率。",
    "接通 AgentDef.model、/subagent-model 和 rlm.spawn(model=...)，把子 Agent 与后台压缩路由到轻模型，根会话保留主模型把关。",
    "压缩摘要置顶 Active Constraints 段并配合 harness.search_history 按需回查旧记录，超长输出改为 UTF-8 安全的头尾截断加恢复提示。",
  ],
  meta: (
    <>
      对照资料：MiniMax Code Technical Report（<code>@minimax/code 0.8.0</code>，2026-12） · 对应源码：
      <code>zig/engine/llm/anthropic.zig</code> · <code>zig/engine/session/session.zig</code> · <code>zig/engine/agent/rlm/scheduler.zig</code> ·{" "}
      <code>zig/engine/session/messages.zig</code>
    </>
  ),
  Body,
}
