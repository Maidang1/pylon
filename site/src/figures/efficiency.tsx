import { Arrows } from "../components/Blog"

/** Figures for the Harness efficiency engineering article. Every color uses CSS d-* classes so both themes work. */

/** Fig 1: Context tax per request and where pylon's single-tool PTC design starts. */
export function ContextTax() {
  return (
    <>
      <Arrows id="ef1" />
      <text x="20" y="26" className="d-text-strong">多工具循环：每轮重复重读</text>
      <rect x="20" y="48" width="320" height="196" rx="8" className="d-box" />
      <text x="34" y="72" className="d-label-muted">请求 j 的输入 L_j = S + D_j + H_j + u_j</text>

      <rect x="34" y="88" width="90" height="32" rx="4" className="d-box-dim" />
      <text x="79" y="108" textAnchor="middle" className="d-mono d-small">S 系统提示</text>
      <rect x="130" y="88" width="196" height="32" rx="4" className="d-box-deny" />
      <text x="228" y="108" textAnchor="middle" className="d-mono d-small">D_j: 几十上百个工具 Schema</text>

      <rect x="34" y="130" width="292" height="58" rx="4" className="d-box-ask" />
      <text x="180" y="154" textAnchor="middle" className="d-text-strong">H_j ≈ (j - 1) · g （按轮数二次方增长）</text>
      <text x="180" y="174" textAnchor="middle" className="d-small d-muted">冗长工具输出 + 中途改前缀导致整段缓存失效</text>

      <rect x="34" y="198" width="292" height="30" rx="4" className="d-box" />
      <text x="180" y="218" textAnchor="middle" className="d-mono d-small">u_j: 当轮输入</text>

      <line x1="348" y1="146" x2="376" y2="146" className="d-line-accent" markerEnd="url(#ef1-accent)" />

      <text x="386" y="26" className="d-text-strong">pylon 的起点与补齐的四把锁</text>
      <rect x="386" y="48" width="314" height="196" rx="8" className="d-box-accent" />

      <rect x="400" y="64" width="286" height="38" rx="4" className="d-box-allow" />
      <text x="412" y="87" className="d-mono-strong">python_repl 单工具（D_j 天然极小）</text>

      <rect x="400" y="110" width="286" height="38" rx="4" className="d-box" />
      <text x="412" y="133" className="d-text-strong">1. 窗口冻结 + cache_control 断点</text>

      <rect x="400" y="156" width="286" height="38" rx="4" className="d-box" />
      <text x="412" y="179" className="d-text-strong">2. 90/10 子模型路由 + 3. 检索回查</text>

      <rect x="400" y="202" width="286" height="32" rx="4" className="d-box" />
      <text x="412" y="222" className="d-text-strong">4. 头尾截断 + TUI 实时可观测</text>
    </>
  )
}

/** Fig 2: Compaction-window prefix freeze + Anthropic cache_control breakpoints. */
export function WindowFreeze() {
  return (
    <>
      <Arrows id="ef2" />
      <text x="20" y="26" className="d-text-strong">之前：每一步重拼系统提示词，前缀随时失效</text>
      <rect x="20" y="42" width="680" height="74" rx="8" className="d-box" />
      <rect x="36" y="56" width="160" height="44" rx="4" className="d-box-dim" />
      <text x="116" y="82" textAnchor="middle" className="d-mono d-small">Base + AGENTS.md</text>
      <rect x="206" y="56" width="170" height="44" rx="4" className="d-box-deny" />
      <text x="291" y="75" textAnchor="middle" className="d-mono d-small">Skills / MCP / Mode</text>
      <text x="291" y="92" textAnchor="middle" className="d-small d-text-deny">中途变动 → 击穿整段缓存</text>
      <rect x="386" y="56" width="298" height="44" rx="4" className="d-box-ask" />
      <text x="535" y="75" textAnchor="middle" className="d-mono d-small">对话历史 H_j</text>
      <text x="535" y="92" textAnchor="middle" className="d-small d-muted">后面全部按未命中重新计费</text>

      <text x="20" y="148" className="d-text-strong">现在：单个压缩窗口内冻结前缀，变更追加到末尾</text>
      <rect x="20" y="164" width="680" height="114" rx="8" className="d-box-allow" />

      <rect x="36" y="182" width="248" height="52" rx="4" className="d-box" />
      <text x="160" y="204" textAnchor="middle" className="d-mono d-small">system（首轮冻结，字节不变）</text>
      <text x="160" y="222" textAnchor="middle" className="d-small d-text-allow">ephemeral 断点 #1</text>

      <rect x="294" y="182" width="122" height="52" rx="4" className="d-box" />
      <text x="355" y="204" textAnchor="middle" className="d-mono d-small">python_repl</text>
      <text x="355" y="222" textAnchor="middle" className="d-small d-text-allow">断点 #2</text>

      <rect x="426" y="182" width="126" height="52" rx="4" className="d-box" />
      <text x="489" y="204" textAnchor="middle" className="d-mono d-small">稳定历史前缀</text>
      <text x="489" y="222" textAnchor="middle" className="d-small d-text-allow">断点 #3（跳过 thinking）</text>

      <rect x="562" y="182" width="122" height="52" rx="4" className="d-box-accent" />
      <text x="623" y="204" textAnchor="middle" className="d-mono d-small">developer 变更通知</text>
      <text x="623" y="222" textAnchor="middle" className="d-small d-muted">仅新增部分计费</text>

      <text x="36" y="262" className="d-small d-muted">
        压缩、撤销/重做或重开会话时清空冻结窗口，下一轮自然按最新状态重建前缀
      </text>
    </>
  )
}

/** Fig 3: 90/10 asymmetric model routing across root, compaction, and subagents. */
export function ModelAsymmetry() {
  return (
    <>
      <Arrows id="ef3" />
      <rect x="20" y="34" width="230" height="196" rx="8" className="d-box-solid-accent" />
      <text x="135" y="64" textAnchor="middle" className="d-title d-on-accent">主会话（根模型）</text>
      <text x="135" y="88" textAnchor="middle" className="d-small d-on-accent">~10% 关键决策与验收 Token</text>
      <rect x="38" y="110" width="194" height="102" rx="6" className="d-box" />
      <text x="135" y="134" textAnchor="middle" className="d-text-strong">拆解需求 · 约束把关</text>
      <text x="135" y="156" textAnchor="middle" className="d-text">审阅子任务交付结果</text>
      <text x="135" y="178" textAnchor="middle" className="d-text">紧耦合单线程攻坚</text>
      <text x="135" y="198" textAnchor="middle" className="d-mono d-small">safety reviewer / /refine</text>

      <line x1="254" y1="92" x2="332" y2="74" className="d-line-accent" markerEnd="url(#ef3-accent)" />
      <text x="293" y="72" textAnchor="middle" className="d-mono d-small">1. 显式 model=</text>
      <line x1="254" y1="132" x2="332" y2="132" className="d-line" markerEnd="url(#ef3-ink)" />
      <text x="293" y="124" textAnchor="middle" className="d-mono d-small">2. AgentDef.model</text>
      <line x1="254" y1="174" x2="332" y2="192" className="d-line-allow" markerEnd="url(#ef3-allow)" />
      <text x="293" y="200" textAnchor="middle" className="d-mono d-small">3. /subagent-model</text>

      <rect x="336" y="34" width="364" height="114" rx="8" className="d-box-allow" />
      <text x="354" y="60" className="d-text-strong">子 Agent 会话（rlm.spawn / gather / factory）</text>
      <text x="354" y="82" className="d-small d-muted">~90% 有界探索与批量执行 Token 路由到更快更便宜的模型</text>
      <rect x="354" y="96" width="156" height="36" rx="4" className="d-box" />
      <text x="432" y="118" textAnchor="middle" className="d-mono d-small">worker-1 (haiku/flash)</text>
      <rect x="526" y="96" width="156" height="36" rx="4" className="d-box" />
      <text x="604" y="118" textAnchor="middle" className="d-mono d-small">worker-2 (haiku/flash)</text>

      <rect x="336" y="164" width="364" height="66" rx="8" className="d-box" />
      <text x="354" y="190" className="d-text-strong">后台上下文压缩（compactHistory）</text>
      <text x="354" y="212" textAnchor="middle" className="d-small" opacity="0"> </text>
      <text x="354" y="212" className="d-small d-muted">同样优先走 subagent_model；未配置时自动继承主模型</text>
    </>
  )
}

/** Fig 4: Compaction preserving Active Constraints + on-demand harness.search_history across compactions. */
export function CompactSearch() {
  return (
    <>
      <Arrows id="ef4" />
      <text x="20" y="26" className="d-text-strong">压缩时锁住约束，需要旧细节再按需回查</text>

      <rect x="20" y="44" width="210" height="176" rx="8" className="d-box" />
      <text x="125" y="68" textAnchor="middle" className="d-text-strong">活跃分支 Journal（树形）</text>
      <rect x="36" y="82" width="178" height="28" rx="4" className="d-box-dim" />
      <text x="125" y="100" textAnchor="middle" className="d-mono d-small">turn 1..5（已压缩前原文）</text>
      <rect x="36" y="118" width="178" height="28" rx="4" className="d-box-accent" />
      <text x="125" y="136" textAnchor="middle" className="d-mono d-small">compaction 摘要节点</text>
      <rect x="36" y="154" width="178" height="28" rx="4" className="d-box" />
      <text x="125" y="172" textAnchor="middle" className="d-mono d-small">turn 6..N（当前上下文）</text>
      <text x="125" y="206" textAnchor="middle" className="d-small d-muted">被 undo 掉的旁支不参与检索</text>

      <line x1="230" y1="132" x2="274" y2="92" className="d-line-accent" markerEnd="url(#ef4-accent)" />
      <line x1="230" y1="168" x2="274" y2="168" className="d-line-allow" markerEnd="url(#ef4-allow)" />

      <rect x="278" y="44" width="422" height="80" rx="8" className="d-box-accent" />
      <text x="294" y="68" className="d-text-strong">摘要头部固定段：## Active Constraints &amp; User Corrections</text>
      <text x="294" y="90" className="d-small d-muted">连压多次也不丢失用户的硬约束与纠偏；窗口解冻后作为新前缀</text>
      <text x="294" y="110" className="d-mono d-small">unfreezeInstructionsLocked() → 下一轮重建 prefix</text>

      <rect x="278" y="138" width="422" height="82" rx="8" className="d-box-allow" />
      <text x="294" y="164" className="d-mono-strong">harness.search_history(query, role=None, limit=10)</text>
      <text x="294" y="186" textAnchor="start" className="d-small">沿着当前 pathSet 跨过 compaction 节点做词项匹配，只回传命中位置</text>
      <text x="294" y="206" className="d-small d-muted">前后约 400 字节 UTF-8 片段，避免把整段历史重新灌回上下文</text>
    </>
  )
}

/** Fig 5: Head+tail truncation with recovery hints + TUI observability. */
export function HeadTailAndTui() {
  return (
    <>
      <Arrows id="ef5" />
      <text x="20" y="26" className="d-text-strong">超长输出保留头尾 + 给出下一步取回指令</text>
      <rect x="20" y="42" width="680" height="106" rx="8" className="d-box" />

      <rect x="36" y="60" width="180" height="66" rx="4" className="d-box-allow" />
      <text x="126" y="88" textAnchor="middle" className="d-text-strong">头部（2/3 预算）</text>
      <text x="126" y="108" textAnchor="middle" className="d-small d-muted">命令上下文 / 开头摘要</text>

      <rect x="226" y="60" width="248" height="66" rx="4" className="d-box-ask" />
      <text x="350" y="84" textAnchor="middle" className="d-mono d-small">...(N bytes omitted)...</text>
      <text x="350" y="104" textAnchor="middle" className="d-small">提示读取 _last_overflow_output</text>
      <text x="350" y="120" textAnchor="middle" className="d-small d-muted">或 rlm.messages(task_id=...) / rg</text>

      <rect x="484" y="60" width="200" height="66" rx="4" className="d-box-allow" />
      <text x="584" y="88" textAnchor="middle" className="d-text-strong">尾部（1/3 预算）</text>
      <text x="584" y="108" textAnchor="middle" className="d-small d-muted">报错堆栈 / 测试结论</text>

      <text x="20" y="178" className="d-text-strong">TUI 上直接看到缓存、路由与窗口状态</text>
      <rect x="20" y="192" width="680" height="72" rx="8" className="d-box-dim" />
      <text x="38" y="220" className="d-mono-strong">claude-sonnet · repo · ask ⇧Tab · Context 84% left · Cache 92% · sub:haiku</text>
      <text x="38" y="244" className="d-small d-muted">状态栏实时显示 Cache 命中率与 sub: 模型；/context 列出前缀冻结状态与分项 Token；/rlm 树展示子任务模型</text>
    </>
  )
}
