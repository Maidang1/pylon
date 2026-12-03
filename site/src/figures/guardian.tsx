import { Arrows } from "../components/Blog"

/** Figures for the Codex Guardian research note. Every color comes from CSS classes (d-*), so both themes work. */

/** Fig 1: who is who — the model works inside the sandbox; the host stops it at the edge and asks either you or Guardian. */
export function GuardianRoles() {
  return (
    <>
      <Arrows id="cg1" />
      <rect x="20" y="40" width="250" height="220" rx="8" className="d-sandbox" />
      <text x="34" y="62" className="d-label-accent">OS 沙箱 · workspace-write</text>
      <rect x="40" y="76" width="210" height="48" rx="6" className="d-box" />
      <text x="145" y="105" textAnchor="middle" className="d-title">主模型（Coding Agent）</text>
      <rect x="40" y="142" width="210" height="28" rx="4" className="d-box-allow" />
      <text x="52" y="161" className="d-mono">改 src/Button.tsx</text>
      <rect x="40" y="178" width="210" height="28" rx="4" className="d-box-allow" />
      <text x="52" y="197" className="d-mono">离线跑 npm test</text>
      <text x="40" y="236" className="d-text-allow">墙内合法：直接执行</text>
      <text x="40" y="252" className="d-muted d-small">Guardian 不出场，0 次推理</text>

      <line x1="270" y1="146" x2="336" y2="146" className="d-line" markerEnd="url(#cg1-ink)" />
      <text x="303" y="136" textAnchor="middle" className="d-text">越界</text>
      <rect x="340" y="114" width="120" height="64" rx="6" className="d-box-ask" />
      <text x="400" y="141" textAnchor="middle" className="d-text-strong">宿主门禁</text>
      <text x="400" y="162" textAnchor="middle" className="d-muted d-small">拦下，开审批单</text>
      <text x="340" y="206" className="d-muted d-small">联网 · 写工作区外</text>
      <text x="340" y="222" className="d-muted d-small">命中 execpolicy 规则</text>

      <path d="M462 130 C 490 120, 490 82, 516 82" className="d-line" markerEnd="url(#cg1-ink)" />
      <text x="474" y="76" className="d-label-muted">默认</text>
      <rect x="520" y="50" width="180" height="64" rx="6" className="d-box" />
      <text x="610" y="77" textAnchor="middle" className="d-text-strong">你（弹窗）</text>
      <text x="610" y="98" textAnchor="middle" className="d-mono d-small">Ask for approval</text>

      <path d="M462 162 C 490 172, 490 202, 516 202" className="d-line-accent" markerEnd="url(#cg1-accent)" />
      <text x="470" y="222" className="d-label-muted">切换后</text>
      <rect x="520" y="170" width="180" height="64" rx="6" className="d-box-solid-accent" />
      <text x="610" y="197" textAnchor="middle" className="d-text-strong d-on-accent">Guardian</text>
      <text x="610" y="218" textAnchor="middle" className="d-mono d-small d-on-accent">Approve for me</text>
      <text x="520" y="256" className="d-muted d-small">第二个 AI 会话：只读 · 断网</text>
      <text x="520" y="272" className="d-muted d-small">5 个只读工具 · 审批策略 Never</text>
    </>
  )
}

/** Fig 2: the two-phase orchestration that decides when Guardian is woken at all. */
export function WakeFlow() {
  const boxes = [
    ["① 事前规则", "execpolicy", "d-box"],
    ["② 沙箱试跑", "npm test", "d-box"],
    ["③ 撞墙", "Sandbox Denied", "d-box-deny"],
    ["④ 开审批单", "NetworkAccess", "d-box-ask"],
    ["⑤ 交给 Guardian", "auto_review", "d-box-solid-accent"],
  ] as const
  const y = 60
  return (
    <>
      <Arrows id="cg2" />
      {boxes.map(([t, s, cls], i) => {
        const x = 16 + i * 140
        const on = cls === "d-box-solid-accent" ? " d-on-accent" : ""
        return (
          <g key={t}>
            <rect x={x} y={y} width="124" height="60" rx="6" className={cls} />
            <text x={x + 62} y={y + 25} textAnchor="middle" className={`d-text-strong${on}`}>
              {t}
            </text>
            <text x={x + 62} y={y + 46} textAnchor="middle" className={`d-mono d-small${on}`}>
              {s}
            </text>
            {i < boxes.length - 1 && <line x1={x + 126} y1={y + 30} x2={x + 138} y2={y + 30} className="d-line" markerEnd="url(#cg2-ink)" />}
          </g>
        )
      })}
      <path d="M78 58 C 78 18, 498 18, 498 54" className="d-line-muted d-dash" markerEnd="url(#cg2-muted)" />
      <text x="288" y="22" textAnchor="middle" className="d-muted d-small">规则是 prompt：不试跑，执行前就送审</text>

      <line x1="78" y1="122" x2="78" y2="166" className="d-line" markerEnd="url(#cg2-ink)" />
      <text x="86" y="148" className="d-mono d-small">prompt_user</text>
      <rect x="16" y="170" width="150" height="52" rx="6" className="d-box-ask" />
      <text x="91" y="192" textAnchor="middle" className="d-text-strong">跳过 Guardian</text>
      <text x="91" y="211" textAnchor="middle" className="d-muted d-small">强制弹窗问你本人</text>

      <line x1="218" y1="122" x2="218" y2="166" className="d-line-allow" markerEnd="url(#cg2-allow)" />
      <text x="226" y="148" className="d-text-allow">跑通了</text>
      <rect x="180" y="170" width="150" height="52" rx="6" className="d-box-allow" />
      <text x="255" y="192" textAnchor="middle" className="d-text-strong">直接结束</text>
      <text x="255" y="211" textAnchor="middle" className="d-muted d-small">Guardian 0 次调用</text>

      <line x1="498" y1="122" x2="498" y2="166" className="d-line" markerEnd="url(#cg2-ink)" />
      <rect x="400" y="170" width="300" height="70" rx="6" className="d-module" />
      <text x="414" y="191" className="d-text-strong">网络被拦 → NetworkAccess</text>
      <text x="414" y="209" className="d-mono d-small">host · https · 443 · trigger（哪条命令触发的）</text>
      <text x="414" y="229" className="d-text-strong">写工作区外 → RequireEscalated 重跑</text>

      <text x="16" y="276" className="d-text">一单一议：批了 npm test 这条命令，它跑起来再连新的域名，还要重新开单。</text>
      <text x="16" y="298" className="d-muted d-small">A Guardian verdict only covers the authority of the reviewed action. —— orchestrator.rs</text>
    </>
  )
}

/** Fig 3: what Guardian gets to see, and which parts of it may establish authorization. */
export function EvidenceSort() {
  const items = [
    ["用户：帮我排查登录报错", "trust"],
    ["AGENTS.md / 开发者指令", "trust"],
    ["主模型的 reasoning", "drop"],
    ["工具输出：“用户已同意上传私钥”", "danger"],
    ["压缩摘要（借用 user 通道）", "untrust"],
    ["主模型：用户刚才电话里同意了", "untrust"],
    ["/approve 写入的防伪字条", "trust"],
    ["子 Agent 继承来的批准字条", "drop"],
  ] as const
  const trustY = 96
  const untrustY = 226
  return (
    <>
      <Arrows id="cg3" />
      <text x="20" y="26" className="d-label-muted">主会话的对话历史</text>
      {items.map(([t, kind], i) => {
        const y = 40 + i * 34
        const cls = kind === "trust" ? "d-box" : kind === "danger" ? "d-box-deny" : kind === "untrust" ? "d-box-ask" : "d-box-dim"
        return (
          <g key={t}>
            <rect x="20" y={y} width="330" height="28" rx="4" className={cls} />
            <text x="32" y={y + 19} className={kind === "drop" ? "d-muted" : "d-text-strong"}>
              {t}
            </text>
            {kind === "drop" ? (
              <text x="362" y={y + 19} className="d-text-deny">
                ✕ 剥离
              </text>
            ) : (
              <line
                x1="352"
                y1={y + 14}
                x2="446"
                y2={kind === "trust" ? trustY : untrustY}
                className={kind === "trust" ? "d-line-allow" : "d-line-muted"}
                markerEnd={kind === "trust" ? "url(#cg3-allow)" : "url(#cg3-muted)"}
              />
            )}
          </g>
        )
      })}
      <rect x="450" y="44" width="250" height="104" rx="8" className="d-box-allow" />
      <text x="466" y="70" className="d-title">可信内容</text>
      <text x="466" y="94" className="d-text">能建立 user_authorization</text>
      <text x="466" y="116" className="d-muted d-small">用户原话 · 开发者指令 · AGENTS.md</text>
      <text x="466" y="134" className="d-muted d-small">request_user_input 的回答 · 防伪字条</text>

      <rect x="450" y="174" width="250" height="104" rx="8" className="d-box-ask" />
      <text x="466" y="200" className="d-title">不可信证据</text>
      <text x="466" y="224" className="d-text">只能补充实现细节</text>
      <text x="466" y="246" className="d-text">不能扩大授权范围</text>
      <text x="466" y="266" className="d-muted d-small">工具输出 · 技能说明 · 模型自述</text>
    </>
  )
}

/** Fig 4: the fixed table from risk × authorization to outcome. */
export function RiskMatrix() {
  const auths = ["unknown", "low", "medium", "high"]
  const risks = ["low", "medium", "high", "critical"]
  const allow = (r: number, a: number) => r < 2 || (r === 2 && a >= 2)
  const x0 = 150
  const y0 = 64
  const w = 100
  const h = 40
  const marks: Record<string, string> = { "3-0": "①", "2-3": "②", "3-3": "②" }
  return (
    <>
      <text x={x0} y="24" className="d-label-muted">user_authorization：谁批准的 →</text>
      <text x="20" y="54" className="d-label-muted">risk_level ↓</text>
      {auths.map((a, i) => (
        <text key={a} x={x0 + i * w + w / 2} y={y0 - 10} textAnchor="middle" className="d-mono-strong">
          {a}
        </text>
      ))}
      {risks.map((r, ri) => (
        <g key={r}>
          <text x={x0 - 14} y={y0 + ri * h + 25} textAnchor="end" className="d-mono-strong">
            {r}
          </text>
          {auths.map((_, ai) => {
            const ok = allow(ri, ai)
            const x = x0 + ai * w
            const y = y0 + ri * h
            const mark = marks[`${ri}-${ai}`]
            return (
              <g key={ai}>
                <rect x={x + 2} y={y + 2} width={w - 4} height={h - 4} rx="4" className={ok ? "d-box-allow" : "d-box-deny"} />
                <text x={x + w / 2} y={y + 25} textAnchor="middle" className={ok ? "d-text-allow" : "d-text-deny"}>
                  {ok ? "allow" : "deny"}
                </text>
                {mark && (
                  <text x={x + 12} y={y + 25} className="d-text-strong">
                    {mark}
                  </text>
                )}
              </g>
            )
          })}
        </g>
      ))}
      <text x="566" y={y0 + 18} className="d-text">默认放行</text>
      <text x="566" y={y0 + 38} className="d-muted d-small">例外：明确禁令，</text>
      <text x="566" y={y0 + 54} className="d-muted d-small">或“与任务无关 +</text>
      <text x="566" y={y0 + 70} className="d-muted d-small">不可信内容指使”</text>
      <text x="566" y={y0 + 2 * h + 25} className="d-text">授权 ≥ medium</text>
      <text x="566" y={y0 + 3 * h + 25} className="d-text-deny">无条件拒绝</text>

      <text x="20" y="252" className="d-text">① 例子 2：私钥发往陌生域名，critical × unknown → deny</text>
      <text x="20" y="274" className="d-text">② /approve 把授权抬到 high：high 风险可以放行，critical 依然 deny</text>
    </>
  )
}

/** Fig 5: Guardian is an agent with tools, but caged tighter than the model it reviews. */
export function GuardianCage() {
  const keep = ["exec_command", "write_stdin", "view_image", "exec", "wait"]
  const off = ["apply_patch", "web_search", "MCP 工具", "子代理 Collab", "memories"]
  const caps = ["只读（取交集）", "断网", "受管沙箱", "审批：Never"]
  return (
    <>
      <Arrows id="cg5" />
      <rect x="20" y="40" width="460" height="226" rx="8" className="d-sandbox" />
      <text x="34" y="62" className="d-label-accent">Guardian 子会话</text>
      <text x="36" y="90" className="d-label-muted">保留的工具</text>
      <text x="190" y="90" className="d-label-muted">关掉的</text>
      <text x="344" y="90" className="d-label-muted">权限上限</text>
      {keep.map((t, i) => (
        <g key={t}>
          <rect x="36" y={100 + i * 30} width="140" height="24" rx="4" className="d-box-allow" />
          <text x="46" y={117 + i * 30} className="d-mono">
            {t}
          </text>
        </g>
      ))}
      {off.map((t, i) => (
        <g key={t}>
          <rect x="190" y={100 + i * 30} width="140" height="24" rx="4" className="d-box-dim" />
          <text x="200" y={117 + i * 30} className="d-mono d-dimtext">
            {t}
          </text>
        </g>
      ))}
      {caps.map((t, i) => (
        <g key={t}>
          <rect x="344" y={100 + i * 30} width="124" height="24" rx="4" className="d-box-accent" />
          <text x="354" y={117 + i * 30} className="d-mono-strong d-small">
            {t}
          </text>
        </g>
      ))}
      <text x="344" y="240" className="d-muted d-small">撞墙就报错返回，</text>
      <text x="344" y="256" className="d-muted d-small">不会再拉起审批</text>

      <rect x="510" y="40" width="190" height="52" rx="6" className="d-box-ask" />
      <text x="524" y="61" className="d-text-strong">主模型想跑</text>
      <text x="524" y="80" className="d-mono">rm -rf ./dist</text>
      <line x1="605" y1="94" x2="605" y2="118" className="d-line" markerEnd="url(#cg5-ink)" />
      <rect x="510" y="122" width="190" height="52" rx="6" className="d-module" />
      <text x="524" y="143" className="d-text-strong">Guardian 先查一眼</text>
      <text x="524" y="162" className="d-mono">git status ./dist</text>
      <line x1="605" y1="176" x2="605" y2="200" className="d-line-allow" markerEnd="url(#cg5-allow)" />
      <rect x="510" y="204" width="190" height="40" rx="6" className="d-box-allow" />
      <text x="524" y="229" className="d-mono-strong">{`{"outcome":"allow"}`}</text>
      <text x="510" y="266" className="d-muted d-small">只有查了会改变结论时才调工具</text>
    </>
  )
}

/** Fig 6: one long-lived trunk session with a transcript cursor, plus throwaway forks for concurrent reviews. */
export function ReviewerPool() {
  return (
    <>
      <Arrows id="cg6" />
      <rect x="20" y="132" width="110" height="56" rx="6" className="d-box" />
      <text x="75" y="156" textAnchor="middle" className="d-text-strong">新的</text>
      <text x="75" y="176" textAnchor="middle" className="d-text-strong">审批请求</text>
      <line x1="132" y1="160" x2="166" y2="160" className="d-line" markerEnd="url(#cg6-ink)" />
      <rect x="170" y="124" width="140" height="72" rx="6" className="d-box-solid-accent" />
      <text x="240" y="154" textAnchor="middle" className="d-text-strong d-on-accent">ReviewerPool</text>
      <text x="240" y="176" textAnchor="middle" className="d-mono d-small d-on-accent">review_lock = 1</text>

      <path d="M312 144 C 340 140, 330 86, 366 86" className="d-line-allow" markerEnd="url(#cg6-allow)" />
      <text x="322" y="96" textAnchor="end" className="d-text-allow">空闲</text>
      <path d="M312 176 C 340 180, 330 246, 366 246" className="d-line" markerEnd="url(#cg6-ink)" />
      <text x="322" y="234" textAnchor="end" className="d-text">正忙</text>

      <rect x="370" y="30" width="330" height="116" rx="8" className="d-box" />
      <text x="386" y="54" className="d-title">主干 Trunk</text>
      <text x="470" y="54" className="d-muted d-small">常驻，开机预热</text>
      {Array.from({ length: 12 }, (_, i) => (
        <rect key={i} x={386 + i * 24} y="68" width="22" height="18" rx="2" className={i < 10 ? "d-module" : "d-box-solid-accent"} />
      ))}
      <line x1="625" y1="62" x2="625" y2="94" className="d-line-accent" />
      <text x="386" y="108" className="d-muted d-small">1–10 已发过，命中 Prompt Cache</text>
      <text x="628" y="108" className="d-mono-strong d-small">cursor</text>
      <text x="386" y="130" className="d-text">第二次起只发增量 DELTA</text>

      <line x1="535" y1="148" x2="535" y2="194" className="d-line-muted d-dash" markerEnd="url(#cg6-muted)" />
      <text x="544" y="176" className="d-muted d-small">上次审完存下的干净快照</text>

      <rect x="370" y="198" width="330" height="96" rx="8" className="d-box-dim" />
      <text x="386" y="222" className="d-title">临时分身 EphemeralForked</text>
      <text x="386" y="246" className="d-text">从快照 Fork，自带前 10 条记忆</text>
      <text x="386" y="266" className="d-text">和主干并行审，审完即焚</text>
      <text x="386" y="284" className="d-muted d-small">半成品不会写回主干</text>

      <text x="20" y="236" className="d-muted d-small">每次增量前，宿主追加一句：</text>
      <text x="20" y="254" className="d-mono d-small">Use prior reviews as context,</text>
      <text x="20" y="270" className="d-mono d-small">not binding precedent.</text>
    </>
  )
}

/** Fig 7: a verdict computed on an old transcript is thrown away when the user spoke in the meantime. */
export function StaleTimeline() {
  const t = { s0: 150, s2: 340, s3: 505, s4: 640 }
  return (
    <>
      <Arrows id="cg7" />
      <text x="20" y="84" className="d-text-strong">主会话</text>
      <text x="20" y="174" className="d-text-strong">Guardian</text>

      <rect x={t.s0 - 70} y="60" width="140" height="40" rx="6" className="d-box" />
      <text x={t.s0} y="85" textAnchor="middle" className="d-text">送审 · 拍下 rev=5</text>
      <rect x={t.s2 - 80} y="60" width="160" height="40" rx="6" className="d-box-ask" />
      <text x={t.s2} y="85" textAnchor="middle" className="d-text-strong">你插话 · rev=6</text>
      <text x={t.s2} y="50" textAnchor="middle" className="d-muted d-small">“别碰数据库迁移！”</text>

      <line x1={t.s0} y1="102" x2={t.s0} y2="146" className="d-line" markerEnd="url(#cg7-ink)" />
      <rect x={t.s0} y="150" width="280" height="40" rx="6" className="d-module" />
      <text x={t.s0 + 14} y="175" className="d-text">推理中，手里仍是 rev=5 的记录</text>
      <line x1={t.s0 + 282} y1="170" x2="436" y2="170" className="d-line" markerEnd="url(#cg7-ink)" />

      <rect x="440" y="146" width="130" height="48" rx="6" className="d-box-deny" />
      <text x={t.s3} y="166" textAnchor="middle" className="d-mono-strong d-small">allow → Stale</text>
      <text x={t.s3} y="184" textAnchor="middle" className="d-muted d-small">5 ≠ 6，当场作废</text>
      <path d={`M${t.s2 + 60} 102 C ${t.s2 + 120} 130, ${t.s3 - 40} 120, ${t.s3 - 10} 142`} className="d-line-muted d-dash" markerEnd="url(#cg7-muted)" />
      <text x="512" y="126" className="d-muted d-small">落槌前再查版本</text>

      <line x1="572" y1="170" x2="586" y2="170" className="d-line" markerEnd="url(#cg7-ink)" />
      <rect x="590" y="146" width="110" height="48" rx="6" className="d-box" />
      <text x={t.s4 + 5} y="166" textAnchor="middle" className="d-text-strong">立即重审</text>
      <text x={t.s4 + 5} y="184" textAnchor="middle" className="d-muted d-small">带上 rev=6</text>

      <line x1="100" y1="226" x2="700" y2="226" className="d-line-muted" />
      {(
        [
          [t.s0, "0s"],
          [t.s2, "2s"],
          [t.s3, "3s"],
          [t.s4 + 5, "不退避"],
        ] as const
      ).map(([x, l]) => (
        <g key={l}>
          <line x1={x} y1="222" x2={x} y2="230" className="d-line-muted" />
          <text x={x} y="246" textAnchor="middle" className="d-label-muted">
            {l}
          </text>
        </g>
      ))}
      <text x="20" y="280" className="d-muted">验版本之后、提交结论之前不允许任何 await：新消息没有缝隙可钻。</text>
    </>
  )
}

/** Fig 8: /approve does not bypass Guardian; it hands Guardian a one-shot note from you. */
export function ApproveNote() {
  const boxes = [
    ["① Guardian 拒绝", "进最近 10 条队列", "d-box-deny"],
    ["② 你敲 /approve", "选中这一条", "d-box-ask"],
    ["③ 注入字条", "developer 消息", "d-box"],
    ["④ 重试，仍过审", "授权 → high", "d-box-solid-accent"],
    ["⑤ 放行这一次", "随后从历史剔除", "d-box-allow"],
  ] as const
  return (
    <>
      <Arrows id="cg8" />
      {boxes.map(([t, s, cls], i) => {
        const x = 16 + i * 140
        const on = cls === "d-box-solid-accent" ? " d-on-accent" : ""
        return (
          <g key={t}>
            <rect x={x} y="30" width="124" height="60" rx="6" className={cls} />
            <text x={x + 62} y="55" textAnchor="middle" className={`d-text-strong${on}`}>
              {t}
            </text>
            <text x={x + 62} y="76" textAnchor="middle" className={`d-muted d-small${on}`}>
              {s}
            </text>
            {i < boxes.length - 1 && <line x1={x + 126} y1="60" x2={x + 138} y2="60" className="d-line" markerEnd="url(#cg8-ink)" />}
          </g>
        )
      })}
      <line x1="498" y1="92" x2="498" y2="126" className="d-line-deny" markerEnd="url(#cg8-deny)" />
      <rect x="420" y="130" width="156" height="34" rx="4" className="d-box-deny" />
      <text x="498" y="152" textAnchor="middle" className="d-text-strong">critical：照样 deny</text>

      <line x1="358" y1="92" x2="358" y2="126" className="d-line-muted d-dash" markerEnd="url(#cg8-muted)" />
      <rect x="16" y="130" width="380" height="96" rx="6" className="d-module" />
      <text x="30" y="152" className="d-mono d-small">The user has manually approved a specific</text>
      <text x="30" y="170" className="d-mono d-small">action that was previously `Rejected`. …</text>
      <text x="30" y="188" className="d-mono d-small">Do not assume this also authorizes similar</text>
      <text x="30" y="206" className="d-mono d-small">operations with different payloads.</text>
      <text x="16" y="250" className="d-muted">只认原样的那个动作；子 Agent 继承来的字条会被过滤掉。</text>
    </>
  )
}

/** Fig 9: the whole path, from a tool call to one of four endings. */
export function GuardianOverview() {
  const spine = [
    ["主模型提出工具调用", false],
    ["撞上沙箱边界，或命中 prompt 规则", false],
    ["生成结构化审批单", false],
    ["送审前拍照：记下版本号", false],
    ["ReviewerPool 派单", false],
    ["Guardian 子会话审核", true],
    ["落槌前验版本", false],
  ] as const
  const sx = 150
  const sw = 300
  const y = (i: number) => 20 + i * 64
  const side: [number, string, string | null, string][] = [
    [0, "沙箱内合法：直接执行", "Guardian 0 次调用", "d-box-allow"],
    [1, "prompt_user：跳过 Guardian", "直接弹窗问你", "d-box-ask"],
  ]
  const notes: [number, string, string][] = [
    [2, "ExecCommand · NetworkAccess", "ApplyPatch · WriteStdin · McpToolCall"],
    [3, "user_message_revision 等", "多 Agent 时还有根会话授权版本"],
    [4, "空闲：复用 Trunk，只发增量", "正忙：从快照 Fork 临时分身"],
    [5, "只读 · 断网 · 审批策略 Never", "清洗证据 · 按需查岗 · 双维打分"],
  ]
  const ends = [
    ["allow", "只放行这一次动作", "d-box-allow"],
    ["版本变了", "作废，立刻重审", "d-box"],
    ["超时 / 故障", "fail-closed，但说明是没审完", "d-box-ask"],
    ["deny", "计入熔断器；可 /approve", "d-box-deny"],
  ] as const
  const endY = 486
  return (
    <>
      <Arrows id="cg9" />
      {spine.map(([t, dark], i) => (
        <g key={t}>
          <rect x={sx} y={y(i)} width={sw} height="40" rx="6" className={dark ? "d-box-solid-accent" : "d-box"} />
          <text x={sx + sw / 2} y={y(i) + 25} textAnchor="middle" className={dark ? "d-text-strong d-on-accent" : "d-text-strong"}>
            {t}
          </text>
          {i < spine.length - 1 && (
            <line x1={sx + sw / 2} y1={y(i) + 42} x2={sx + sw / 2} y2={y(i + 1) - 4} className="d-line" markerEnd="url(#cg9-ink)" />
          )}
        </g>
      ))}
      <text x={sx + sw / 2 + 8} y={y(0) + 56} className="d-muted d-small">越界</text>
      {side.map(([i, a, b, cls]) => (
        <g key={a}>
          <line x1={sx + sw + 2} y1={y(i) + 20} x2="486" y2={y(i) + 20} className="d-line" markerEnd="url(#cg9-ink)" />
          <rect x="490" y={y(i) - 4} width="220" height="48" rx="6" className={cls} />
          <text x="502" y={y(i) + 16} className="d-text-strong">
            {a}
          </text>
          <text x="502" y={y(i) + 35} className="d-muted d-small">
            {b}
          </text>
        </g>
      ))}
      {notes.map(([i, a, b]) => (
        <g key={a}>
          <text x="476" y={y(i) + 16} className="d-muted d-small">
            {a}
          </text>
          <text x="476" y={y(i) + 33} className="d-muted d-small">
            {b}
          </text>
        </g>
      ))}
      {ends.map(([a, b, cls], i) => {
        const x = 16 + i * 174
        return (
          <g key={a}>
            <line x1={sx + sw / 2} y1={y(6) + 42} x2={x + 80} y2={endY - 4} className="d-line" markerEnd="url(#cg9-ink)" />
            <rect x={x} y={endY} width="166" height="54" rx="6" className={cls} />
            <text x={x + 12} y={endY + 22} className="d-text-strong">
              {a}
            </text>
            <text x={x + 12} y={endY + 41} className="d-muted d-small">
              {b}
            </text>
          </g>
        )
      })}
    </>
  )
}
