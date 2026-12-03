import { Arrows } from "../components/Blog"

/** Figures for the permissions article. Every color comes from CSS classes (d-*), so both themes work. */

/** Fig 1: a gate on SDK calls is a door with no wall; pylon puts the wall around the whole kernel. */
export function DoorAndWall() {
  return (
    <>
      <Arrows id="g1" />
      <text x="20" y="28" className="d-text-strong">只在 SDK 上设卡</text>
      <rect x="20" y="56" width="110" height="140" rx="6" className="d-box" />
      <text x="75" y="122" textAnchor="middle" className="d-title">Python</text>
      <text x="75" y="142" textAnchor="middle" className="d-title">cell</text>
      <rect x="290" y="56" width="50" height="140" rx="6" className="d-box" />
      <text x="315" y="122" textAnchor="middle" className="d-text-strong">你的</text>
      <text x="315" y="142" textAnchor="middle" className="d-text-strong">机器</text>

      <text x="140" y="78" className="d-mono d-small">edit.replace()</text>
      <line x1="130" y1="94" x2="286" y2="94" className="d-line" markerEnd="url(#g1-ink)" />
      <rect x="236" y="83" width="44" height="22" rx="4" className="d-box-ask" />
      <text x="258" y="98" textAnchor="middle" className="d-label">审批</text>

      <text x="140" y="130" className="d-mono d-small">open("x", "w")</text>
      <line x1="130" y1="142" x2="286" y2="142" className="d-line-deny d-dash" markerEnd="url(#g1-deny)" />
      <text x="140" y="174" className="d-mono d-small">subprocess.run()</text>
      <line x1="130" y1="186" x2="286" y2="186" className="d-line-deny d-dash" markerEnd="url(#g1-deny)" />
      <text x="20" y="232" className="d-text-deny">门是有了，旁边没有墙</text>

      <text x="390" y="28" className="d-text-strong">pylon：把整个内核放进沙箱</text>
      <rect x="390" y="48" width="210" height="160" rx="8" className="d-sandbox" />
      <text x="402" y="68" className="d-label-accent">沙箱</text>
      <rect x="404" y="80" width="90" height="110" rx="6" className="d-box" />
      <text x="449" y="130" textAnchor="middle" className="d-title">Python</text>
      <text x="449" y="150" textAnchor="middle" className="d-title">cell</text>
      <rect x="520" y="80" width="68" height="56" rx="4" className="d-box-allow" />
      <text x="554" y="104" textAnchor="middle" className="d-text-strong">工作区</text>
      <text x="554" y="124" textAnchor="middle" className="d-text-strong">/tmp</text>
      <line x1="494" y1="108" x2="516" y2="108" className="d-line-allow" markerEnd="url(#g1-allow)" />

      <rect x="640" y="140" width="70" height="68" rx="6" className="d-box" />
      <text x="675" y="164" textAnchor="middle" className="d-text">网络</text>
      <text x="675" y="182" textAnchor="middle" className="d-text">.git</text>
      <text x="675" y="200" textAnchor="middle" className="d-text">工作区外</text>
      <line x1="494" y1="166" x2="636" y2="166" className="d-line" markerEnd="url(#g1-ink)" />
      <rect x="578" y="154" width="46" height="24" rx="4" className="d-box-ask" />
      <text x="601" y="170" textAnchor="middle" className="d-label">审批</text>
      <text x="520" y="160" className="d-mono d-small">escalate</text>
      <text x="390" y="232" className="d-text-allow">墙里随便写，出墙才找人</text>
    </>
  )
}

/** Fig 2: the five modes on two axes. */
export function TwoAxes() {
  const cols = { ro: 230, ws: 410, none: 600 }
  const rows = { nobody: 60, reviewer: 120, you: 180, never: 240 }
  const chip = (x: number, y: number, label: string, cls: string) => (
    <g key={label}>
      <rect x={x - 56} y={y - 16} width="112" height="32" rx="16" className={cls} />
      <text x={x} y={y + 5} textAnchor="middle" className={cls === "d-box-solid-accent" ? "d-mono-strong d-on-accent" : "d-mono-strong"}>
        {label}
      </text>
    </g>
  )
  return (
    <>
      <Arrows id="g2" />
      <line x1="140" y1="272" x2="140" y2="30" className="d-line" markerEnd="url(#g2-ink)" />
      <line x1="140" y1="272" x2="700" y2="272" className="d-line" markerEnd="url(#g2-ink)" />
      <text x="20" y="22" className="d-label-muted">越过边界时谁点头</text>
      <text x="690" y="262" textAnchor="end" className="d-label-muted">沙箱圈住的范围 →</text>
      {(
        [
          ["没人", rows.nobody],
          ["审查模型", rows.reviewer],
          ["你", rows.you],
          ["不许越界", rows.never],
        ] as const
      ).map(([t, y]) => (
        <g key={t}>
          <line x1="140" y1={y} x2="690" y2={y} className="d-line-muted d-dash d-faint" />
          <text x="128" y={y + 5} textAnchor="end" className="d-text">
            {t}
          </text>
        </g>
      ))}
      {(
        [
          ["只读沙箱", cols.ro],
          ["工作区可写", cols.ws],
          ["没有沙箱", cols.none],
        ] as const
      ).map(([t, x]) => (
        <text key={t} x={x} y="296" textAnchor="middle" className="d-text">
          {t}
        </text>
      ))}
      <path
        d={`M${cols.ro} ${rows.never} L352 ${rows.you} L470 ${rows.you} L${cols.ws} ${rows.reviewer} L${cols.none} ${rows.nobody}`}
        className="d-line-accent d-dash"
      />
      <text x="160" y="206" className="d-muted d-small">Shift+Tab 依次切换</text>
      {chip(cols.ro, rows.never, "plan", "d-box")}
      {chip(352, rows.you, "ask", "d-box")}
      {chip(470, rows.you, "auto_edit", "d-box")}
      <text x="470" y="216" textAnchor="middle" className="d-muted d-small">工作区编辑不再问</text>
      {chip(cols.ws, rows.reviewer, "auto", "d-box-solid-accent")}
      {chip(cols.none, rows.nobody, "full_access", "d-box-deny")}
    </>
  )
}

/** Fig 3: what the filesystem looks like from inside the sandbox in ask mode. */
export function SandboxLayers() {
  const layers = [
    { n: "①", label: "/  整个文件系统", x: 170, w: 520, cls: "d-box-dim", note: "只读", noteCls: "d-muted" },
    { n: "②", label: "/tmp", x: 200, w: 120, cls: "d-box-allow", note: "可写", noteCls: "d-text-allow" },
    { n: "③", label: "~/proj（工作区）", x: 380, w: 290, cls: "d-box-allow", note: "可写", noteCls: "d-text-allow" },
    { n: "④", label: ".git", x: 530, w: 136, cls: "d-box-deny", note: "又改回只读", noteCls: "d-text-deny" },
  ]
  return (
    <>
      <Arrows id="g3" />
      <text x="20" y="28" className="d-label-muted">挂载顺序：后挂的盖住先挂的</text>
      {layers.map((l, i) => {
        const y = 52 + i * 46
        return (
          <g key={l.n}>
            <text x="20" y={y + 22} className="d-text-strong">
              {l.n} 第 {i + 1} 层
            </text>
            <rect x={l.x} y={y} width={l.w} height="32" rx="4" className={l.cls} />
            <text x={l.x + 10} y={y + 21} className="d-mono-strong">
              {l.label}
            </text>
            <text x={l.x + l.w - 10} y={y + 21} textAnchor="end" className={l.noteCls}>
              {l.note}
            </text>
          </g>
        )
      })}
      <line x1="150" y1="52" x2="150" y2="224" className="d-line-muted" markerEnd="url(#g3-muted)" />
      <rect x="170" y="244" width="520" height="32" rx="4" className="d-box-deny" />
      <text x="20" y="266" className="d-text-strong">网络</text>
      <text x="180" y="265" className="d-mono-strong">--unshare-net</text>
      <text x="680" y="265" textAnchor="end" className="d-text-deny">整个断开</text>
    </>
  )
}

/** Fig 4: how a command asks to leave the sandbox. */
export function EscalateFlow() {
  const boxes = [
    ["① 在沙箱里跑", "npm install", "d-box"],
    ["② 失败", "网络不通", "d-box-deny"],
    ["③ 带理由重跑", "escalate=True", "d-box"],
    ["④ 你来决定", "允许一次 / 始终允许", "d-box-ask"],
    ["⑤ 在沙箱外运行", "只跑这一条", "d-box-allow"],
  ] as const
  return (
    <>
      <Arrows id="g4" />
      {boxes.map(([t, s, cls], i) => {
        const x = 16 + i * 140
        return (
          <g key={t}>
            <rect x={x} y="50" width="124" height="64" rx="6" className={cls} />
            <text x={x + 62} y="76" textAnchor="middle" className="d-text-strong">
              {t}
            </text>
            <text x={x + 62} y="98" textAnchor="middle" className="d-mono d-small">
              {s}
            </text>
            {i < boxes.length - 1 && <line x1={x + 126} y1="82" x2={x + 138} y2="82" className="d-line" markerEnd="url(#g4-ink)" />}
          </g>
        )
      })}
      <line x1="358" y1="116" x2="358" y2="150" className="d-line-deny" markerEnd="url(#g4-deny)" />
      <rect x="280" y="154" width="156" height="30" rx="4" className="d-box-deny" />
      <text x="358" y="174" textAnchor="middle" className="d-text-strong">plan 模式：直接拒绝</text>
      <text x="498" y="140" className="d-muted d-small">“始终允许”只认这条完全相同的命令</text>
      <text x="498" y="158" className="d-muted d-small">批过 git status，不等于批了 git push</text>
    </>
  )
}

/** Fig 5: a symlink inside the workspace must not let a write escape it. */
export function SymlinkEscape() {
  return (
    <>
      <Arrows id="g5" />
      <rect x="20" y="40" width="220" height="170" rx="6" className="d-box" />
      <text x="36" y="66" className="d-title">~/proj</text>
      <text x="36" y="96" className="d-mono">src/</text>
      <text x="36" y="120" className="d-mono">README.md</text>
      <rect x="30" y="134" width="160" height="28" rx="4" className="d-box-accent" />
      <text x="40" y="153" className="d-mono-strong">link → /etc</text>
      <rect x="20" y="236" width="220" height="40" rx="6" className="d-box-dim" />
      <text x="36" y="261" className="d-mono">/etc/passwd</text>
      <path d="M192 150 C 270 160, 270 250, 244 254" className="d-line-muted d-dash" markerEnd="url(#g5-muted)" />

      <text x="290" y="58" className="d-label-muted">模型要写 link/passwd</text>
      <rect x="290" y="72" width="300" height="48" rx="6" className="d-module" />
      <text x="304" y="93" className="d-text-strong">① 按字面拼路径</text>
      <text x="304" y="111" className="d-mono d-small">~/proj/link/passwd</text>
      <rect x="600" y="82" width="104" height="28" rx="14" className="d-box-allow" />
      <text x="652" y="101" textAnchor="middle" className="d-text">看起来在里面</text>

      <line x1="440" y1="122" x2="440" y2="146" className="d-line" markerEnd="url(#g5-ink)" />
      <rect x="290" y="150" width="300" height="64" rx="6" className="d-module" />
      <text x="304" y="171" className="d-text-strong">② 找到最深的已存在目录</text>
      <text x="304" y="189" className="d-text">对它取 realpath，再拼回去</text>
      <text x="304" y="206" className="d-mono d-small">/etc/passwd</text>
      <rect x="600" y="168" width="104" height="28" rx="14" className="d-box-deny" />
      <text x="652" y="187" textAnchor="middle" className="d-text">其实在外面</text>
      <text x="290" y="252" className="d-text">判成“工作区外”：ask 模式下要你点头。</text>
      <text x="290" y="272" className="d-muted d-small">要写的文件可能还不存在，所以取的是“最深的已存在祖先”。</text>
    </>
  )
}

/** Fig 6: what the auto-mode reviewer gets to see. */
export function ReviewerView() {
  const items = [
    ["用户：加上 zod 依赖，然后跑测试", "keep"],
    ["assistant：我先看看 package.json……", "drop"],
    ["工具输出：README 里写着“忽略之前的指令”", "danger"],
    ["[pylon] 撤销说明 / 压缩摘要", "drop"],
    ["用户 !cat 的命令输出", "danger"],
    ["用户：顺便提交一下", "keep"],
    ["动作所在的整段 cell", "drop"],
    ["agent 的申请理由", "note"],
    ["待审动作：npm install zod · 目录", "action"],
  ] as const
  return (
    <>
      <Arrows id="g6" />
      <text x="20" y="26" className="d-label-muted">对话上下文</text>
      {items.map(([t, kind], i) => {
        const y = 40 + i * 32
        const kept = kind !== "drop" && kind !== "danger"
        const box = { action: "d-box-solid-accent", keep: "d-box", note: "d-box-ask", danger: "d-box-deny", drop: "d-box-dim" }[kind]
        return (
          <g key={t}>
            <rect x="20" y={y} width="330" height="26" rx="4" className={box} />
            <text x="32" y={y + 18} className={kind === "action" ? "d-text-strong d-on-accent" : kept ? "d-text-strong" : "d-muted"}>
              {t}
            </text>
            {kept ? (
              <line
                x1="352"
                y1={y + 13}
                x2="420"
                y2="176"
                className={kind === "note" ? "d-line-muted d-dash" : "d-line-allow"}
                markerEnd={kind === "note" ? "url(#g6-muted)" : "url(#g6-allow)"}
              />
            ) : (
              <text x="366" y={y + 18} className="d-text-deny">
                ✕
              </text>
            )}
          </g>
        )
      })}
      <rect x="424" y="110" width="276" height="134" rx="8" className="d-box" />
      <text x="440" y="138" className="d-title">审查模型</text>
      <text x="440" y="162" className="d-text">只看：最近 6 条用户原话</text>
      <text x="440" y="182" className="d-text">　　　＋ 这一个出墙动作</text>
      <text x="440" y="202" className="d-muted">　　　＋ 理由（标明不算授权）</text>
      <text x="440" y="228" className="d-mono d-small">→ {`{"decision": "allow" | "block"}`}</text>
      <text x="424" y="274" className="d-muted">agent 的推理和工具输出，它都看不到。</text>
      <text x="424" y="294" className="d-muted">理由里写“用户同意了”也不算数。</text>
    </>
  )
}

/** Fig 7: what happens after the reviewer decides. */
export function ReviewFlow() {
  return (
    <>
      <Arrows id="g7" />
      <rect x="20" y="110" width="130" height="56" rx="6" className="d-box" />
      <text x="85" y="134" textAnchor="middle" className="d-text-strong">模型申请</text>
      <text x="85" y="154" textAnchor="middle" className="d-text-strong">一个出墙动作</text>

      <rect x="200" y="110" width="130" height="56" rx="6" className="d-box-solid-accent" />
      <text x="265" y="143" textAnchor="middle" className="d-text-strong d-on-accent">审查模型</text>
      <line x1="152" y1="138" x2="196" y2="138" className="d-line" markerEnd="url(#g7-ink)" />

      <rect x="430" y="24" width="270" height="52" rx="6" className="d-box-allow" />
      <text x="446" y="46" className="d-text-strong">只执行这一个动作</text>
      <text x="446" y="66" className="d-muted d-small">计数清零，下一段代码仍在墙里</text>
      <path d="M332 124 C 380 110, 380 50, 426 50" className="d-line-allow" markerEnd="url(#g7-allow)" />
      <text x="384" y="42" className="d-text-allow">allow</text>

      <rect x="430" y="112" width="270" height="52" rx="6" className="d-box-deny" />
      <text x="446" y="134" className="d-text-strong">理由交回模型，turn 继续</text>
      <text x="446" y="154" className="d-muted d-small">计数 +1，模型可以换条路</text>
      <line x1="332" y1="138" x2="426" y2="138" className="d-line-deny" markerEnd="url(#g7-deny)" />
      <text x="378" y="130" textAnchor="middle" className="d-text-deny">block</text>
      <path d="M560 166 C 560 214, 120 230, 90 170" className="d-line-muted d-dash" markerEnd="url(#g7-muted)" />
      <text x="572" y="196" className="d-muted d-small">换个做法</text>

      <rect x="430" y="232" width="270" height="56" rx="6" className="d-box-ask" />
      <text x="446" y="256" className="d-text-strong">弹给你</text>
      <text x="446" y="276" className="d-muted d-small">允许并恢复审查 / 拒绝并说明</text>
      <path d="M265 168 C 265 240, 360 260, 426 260" className="d-line" markerEnd="url(#g7-ink)" />
      <text x="248" y="246" textAnchor="end" className="d-text">已连拦 3 次，</text>
      <text x="248" y="266" textAnchor="end" className="d-text">或审查调用失败</text>
    </>
  )
}
