import { Arrows } from "../components/Blog"

/** Figures for the persistence article. Every color comes from CSS classes (d-*), so both themes work. */

/** Fig 1: three kinds of state move together through turns; undo rewinds all three. */
export function ThreeLanes() {
  const lanes = [
    { label: "对话", y: 70, cells: ["（空）", "问 1 · 答 1", "问 1 · 答 1 · 问 2 · 答 2"] },
    { label: "Python 变量", y: 140, cells: ["（空）", "hits, path", "hits, path, r"] },
    { label: "工作区文件", y: 210, cells: ["原样", "loop.zig 改成 60", "loop.zig 改成 60 · 新建 out.txt"] },
  ]
  const segs = [
    { x: 150, w: 76 },
    { x: 244, w: 172 },
    { x: 434, w: 266 },
  ]
  return (
    <>
      <Arrows id="f1" />
      <path d="M690 52 C 690 18, 425 18, 425 46" className="d-line-accent" markerEnd="url(#f1-accent)" />
      <text x="558" y="20" textAnchor="middle" className="d-text-strong">/undo：三条线一起回到这里</text>
      {lanes.map((l) => (
        <g key={l.label}>
          <text x="20" y={l.y + 27} className="d-text-strong">
            {l.label}
          </text>
          {segs.map((s, i) => (
            <g key={i}>
              <rect x={s.x} y={l.y} width={s.w} height="44" rx="5" className={i === 2 ? "d-box-dim" : "d-box"} />
              <text x={s.x + s.w / 2} y={l.y + 27} textAnchor="middle" className={i === 2 ? "d-muted" : "d-text"}>
                {l.cells[i]}
              </text>
            </g>
          ))}
        </g>
      ))}
      <line x1="235" y1="56" x2="235" y2="262" className="d-line-muted d-dash" />
      <line x1="425" y1="50" x2="425" y2="262" className="d-line-accent d-dash" />
      <text x="235" y="282" textAnchor="middle" className="d-label-muted">第 1 轮开始</text>
      <text x="425" y="282" textAnchor="middle" className="d-label">第 2 轮开始</text>
      <text x="690" y="282" textAnchor="end" className="d-label-muted">现在</text>
    </>
  )
}

/** Fig 2: the session file is written top to bottom, but read as a tree; undo hangs a new line under an old node. */
export function FileTree() {
  const rows = [
    ["header", "会话信息（工作区、创建时间）", false],
    ["1 turn", "第 1 轮开始", false],
    ["2 item", "第 1 轮的回答", false],
    ["3 turn", "第 2 轮开始", false],
    ["4 item", "第 2 轮的回答", false],
    ["5 undo", "parent = 2：挂回第 2 轮之前", true],
  ] as const
  return (
    <>
      <Arrows id="f2" />
      <text x="20" y="28" className="d-label-muted">会话文件：只在末尾追加</text>
      {rows.map(([k, v, hot], i) => (
        <g key={k} transform={`translate(20 ${44 + i * 40})`}>
          <rect width="300" height="32" rx="4" className={hot ? "d-box-accent" : "d-module"} />
          <text x="12" y="21" className="d-mono-strong">
            {k}
          </text>
          <text x="78" y="21" className="d-text">
            {v}
          </text>
        </g>
      ))}

      <text x="420" y="28" className="d-label-muted">按 parent_id 读出来：一棵树</text>
      <line x1="460" y1="78" x2="460" y2="132" className="d-line" />
      <line x1="460" y1="164" x2="590" y2="208" className="d-line-muted" />
      <line x1="590" y1="240" x2="590" y2="270" className="d-line-muted" />
      <line x1="460" y1="164" x2="460" y2="208" className="d-line-accent" />

      <circle cx="460" cy="62" r="16" className="d-node" />
      <text x="460" y="67" textAnchor="middle" className="d-mono-strong">1</text>
      <text x="486" y="67" className="d-text">第 1 轮</text>

      <circle cx="460" cy="148" r="16" className="d-node" />
      <text x="460" y="153" textAnchor="middle" className="d-mono-strong">2</text>
      <text x="486" y="153" className="d-text">回答</text>

      <circle cx="590" cy="224" r="16" className="d-node-dim" />
      <text x="590" y="229" textAnchor="middle" className="d-mono">3</text>
      <circle cx="590" cy="286" r="16" className="d-node-dim" />
      <text x="590" y="291" textAnchor="middle" className="d-mono">4</text>
      <text x="616" y="229" className="d-muted">第 2 轮</text>
      <text x="616" y="291" className="d-muted">回答</text>
      <text x="636" y="318" textAnchor="middle" className="d-muted d-small">旧分支原样留着</text>

      <circle cx="460" cy="224" r="16" className="d-node-accent" />
      <text x="460" y="229" textAnchor="middle" className="d-mono-strong d-on-accent">5</text>
      <text x="436" y="262" textAnchor="middle" className="d-text-strong">leaf</text>
      <text x="436" y="280" textAnchor="middle" className="d-muted d-small">最后一行 = 当前位置</text>
    </>
  )
}

/** Fig 3: redo is derived from the tree: three snapshots of the same file. */
export function RedoPanels() {
  const panel = (ox: number, title: string, caption: string, extra: "none" | "redo" | "new") => (
    <g transform={`translate(${ox} 0)`}>
      <text x="0" y="24" className="d-text-strong">
        {title}
      </text>
      <line x1="100" y1="74" x2="150" y2="110" className="d-line-muted" />
      <line x1="150" y1="138" x2="150" y2="168" className="d-line-muted" />
      <line x1="100" y1="74" x2="50" y2="110" className={extra === "none" ? "d-line-accent" : "d-line"} />

      <circle cx="100" cy="60" r="14" className="d-node" />
      <text x="100" y="64" textAnchor="middle" className="d-mono-strong">P</text>
      <circle cx="150" cy="124" r="14" className="d-node-dim" />
      <text x="150" y="128" textAnchor="middle" className="d-mono">T2</text>
      <circle cx="150" cy="182" r="14" className={extra === "redo" ? "d-node" : "d-node-dim"} />
      <text x="150" y="186" textAnchor="middle" className="d-mono">L</text>
      <circle cx="50" cy="124" r="14" className={extra === "none" ? "d-node-accent" : "d-node"} />
      <text x="50" y="128" textAnchor="middle" className={extra === "none" ? "d-mono-strong d-on-accent" : "d-mono-strong"}>
        U
      </text>
      {extra === "none" && (
        <path d="M64 132 C 100 160, 110 182, 134 182" className="d-line-muted d-dash" markerEnd="url(#f3-muted)" />
      )}
      {extra === "none" && (
        <text x="40" y="210" className="d-muted d-small">from_leaf</text>
      )}
      {extra === "redo" && (
        <>
          <line x1="150" y1="196" x2="150" y2="222" className="d-line-accent" />
          <circle cx="150" cy="236" r="14" className="d-node-accent" />
          <text x="150" y="240" textAnchor="middle" className="d-mono-strong d-on-accent">R</text>
        </>
      )}
      {extra === "new" && (
        <>
          <line x1="50" y1="138" x2="50" y2="168" className="d-line-accent" />
          <circle cx="50" cy="182" r="14" className="d-node-accent" />
          <text x="50" y="186" textAnchor="middle" className="d-mono-strong d-on-accent">T3</text>
        </>
      )}
      <text x="0" y="284" className="d-muted">
        {caption}
      </text>
    </g>
  )
  return (
    <>
      <Arrows id="f3" />
      {panel(20, "① 撤销之后", "U 记着从哪来：可以重做", "none")}
      {panel(260, "② 重做", "R 挂回 L 下面：回到撤销前", "redo")}
      {panel(500, "③ 撤销后发了新消息", "往上找不到 U：不能重做", "new")}
    </>
  )
}

/** Fig 4: a kernel snapshot is one record per variable; a bad variable only skips itself. */
export function SnapshotRecords() {
  const rec = (x: number, name: string, blobW: number) => {
    const parts: [string, number, boolean][] = [
      ["长度", 40, false],
      [name, 44, true],
      ["长度", 40, false],
      [`dill(${name})`, blobW, true],
    ]
    let cx = x
    return parts.map(([t, w, strong], i) => {
      const g = (
        <g key={i}>
          <rect x={cx} y="60" width={w} height="40" className="d-module" />
          <text x={cx + w / 2} y="85" textAnchor="middle" className={strong ? "d-mono-strong" : "d-label-muted"}>
            {t}
          </text>
        </g>
      )
      cx += w
      return g
    })
  }
  return (
    <>
      <Arrows id="f4" />
      <text x="20" y="40" className="d-label-muted">kernel-state.dill</text>
      <rect x="20" y="60" width="96" height="40" className="d-box-solid-accent" />
      <text x="68" y="85" textAnchor="middle" className="d-mono-strong d-on-accent">PYLONKS1</text>
      {rec(124, "cfg", 90)}
      {rec(350, "df", 150)}
      <text x="636" y="85" className="d-text-strong">…</text>
      <text x="234" y="52" textAnchor="middle" className="d-muted d-small">一个变量一条记录</text>

      <text x="20" y="170" className="d-label-muted">内核里的变量</text>
      {(
        [
          ["cfg", 190, "ok"],
          ["df", 410, "ok"],
          ["sock", 520, "bad"],
          ["_tmp", 600, "skip"],
          ["sh · edit", 672, "skip"],
        ] as const
      ).map(([n, x, kind]) => (
        <g key={n}>
          <rect
            x={x - 34}
            y="186"
            width="68"
            height="30"
            rx="15"
            className={kind === "ok" ? "d-box-allow" : kind === "bad" ? "d-box-deny" : "d-box-dim"}
          />
          <text x={x} y="206" textAnchor="middle" className={kind === "skip" ? "d-mono d-dimtext" : "d-mono-strong"}>
            {n}
          </text>
        </g>
      ))}
      <line x1="190" y1="186" x2="190" y2="104" className="d-line-allow" markerEnd="url(#f4-allow)" />
      <line x1="410" y1="186" x2="410" y2="104" className="d-line-allow" markerEnd="url(#f4-allow)" />
      <text x="520" y="240" textAnchor="middle" className="d-text-deny">序列化失败</text>
      <text x="520" y="258" textAnchor="middle" className="d-muted d-small">只跳过它自己</text>
      <text x="636" y="240" textAnchor="middle" className="d-muted">不参与快照</text>
      <text x="636" y="258" textAnchor="middle" className="d-muted d-small">下划线开头 / SDK 对象</text>
    </>
  )
}

/** Fig 5: when snapshots are taken, and how a hard link freezes one in place. */
export function SnapshotTimeline() {
  return (
    <>
      <Arrows id="f5" />
      <line x1="30" y1="96" x2="700" y2="96" className="d-line" markerEnd="url(#f5-ink)" />
      <rect x="70" y="80" width="230" height="32" rx="4" className="d-module" />
      <text x="185" y="101" textAnchor="middle" className="d-text">第 1 轮：执行 cell（标记 dirty）</text>
      <rect x="380" y="80" width="230" height="32" rx="4" className="d-module" />
      <text x="495" y="101" textAnchor="middle" className="d-text">第 2 轮：执行 cell</text>

      <circle cx="300" cy="96" r="6" className="d-node-accent" />
      <text x="300" y="52" textAnchor="middle" className="d-text-strong">轮结束：后台拍快照</text>
      <text x="300" y="70" textAnchor="middle" className="d-muted d-small">写到 kernel-state，不挡你</text>

      <circle cx="380" cy="96" r="6" className="d-node-accent" />
      <text x="400" y="140" textAnchor="middle" className="d-text-strong">轮开始：硬链接一份</text>
      <text x="400" y="158" textAnchor="middle" className="d-muted d-small">kernel/2 = 此刻的 kernel-state</text>

      <circle cx="610" cy="96" r="6" className="d-node-accent" />
      <text x="610" y="52" textAnchor="middle" className="d-text-strong">又拍一次</text>
      <text x="610" y="70" textAnchor="middle" className="d-muted d-small">os.replace 换成新文件</text>

      <text x="30" y="214" className="d-mono-strong">kernel/2.dill</text>
      <text x="30" y="258" className="d-mono-strong">kernel-state.dill</text>
      <rect x="380" y="194" width="310" height="30" rx="4" className="d-box" />
      <text x="396" y="214" className="d-text">快照 A：第 1 轮结束时的变量</text>
      <rect x="380" y="238" width="310" height="30" rx="4" className="d-box-accent" />
      <text x="396" y="258" className="d-text">快照 B：第 2 轮结束时的变量</text>
      <line x1="140" y1="209" x2="376" y2="209" className="d-line" markerEnd="url(#f5-ink)" />
      <line x1="170" y1="253" x2="376" y2="253" className="d-line-accent" markerEnd="url(#f5-accent)" />
      <text x="258" y="200" textAnchor="middle" className="d-muted d-small">还指着旧的 A：被“冻结”了</text>
      <text x="273" y="244" textAnchor="middle" className="d-muted d-small">总是指向最新的</text>
    </>
  )
}

/** Fig 6: the shadow git repository lives outside the workspace and never touches the user's .git. */
export function ShadowGit() {
  return (
    <>
      <Arrows id="f6" />
      <rect x="20" y="60" width="190" height="120" rx="6" className="d-box" />
      <text x="36" y="88" className="d-title">你的 .git</text>
      <text x="36" y="112" className="d-mono d-small">HEAD · index · config</text>
      <text x="36" y="130" className="d-mono d-small">hooks · 提交历史</text>
      <text x="36" y="160" className="d-text-deny">pylon 不读也不写</text>

      <rect x="270" y="60" width="190" height="120" rx="6" className="d-box" />
      <text x="286" y="88" className="d-title">工作区文件</text>
      <text x="286" y="112" className="d-mono d-small">src/ · loop.zig · README</text>
      <text x="286" y="130" className="d-muted d-small">.gitignore 照常生效</text>
      <text x="286" y="160" className="d-muted d-small">node_modules 不进快照</text>

      <line x1="214" y1="120" x2="266" y2="120" className="d-line-deny d-dash" />
      <text x="240" y="112" textAnchor="middle" className="d-text-deny">✕</text>

      <rect x="520" y="60" width="180" height="120" rx="6" className="d-box-accent" />
      <text x="536" y="88" className="d-title">shadow 仓库</text>
      <text x="536" y="112" className="d-mono d-small">~/.pylon/shadow/</text>
      <text x="536" y="130" className="d-mono d-small">&lt;路径哈希&gt;.git</text>
      <text x="536" y="160" className="d-muted d-small">每个会话一个 index</text>

      <line x1="464" y1="120" x2="516" y2="120" className="d-line-accent" markerEnd="url(#f6-accent)" />
      <text x="490" y="110" textAnchor="middle" className="d-label">快照</text>

      <text x="520" y="222" className="d-label-muted">每个快照一个 commit，各挂各的 ref</text>
      {[
        ["sess-a/41", 548],
        ["sess-a/97", 620],
        ["sess-b/12", 690],
      ].map(([r, x]) => (
        <g key={r as string}>
          <circle cx={x as number} cy="248" r="8" className="d-node-accent" />
          <text x={x as number} y="276" textAnchor="middle" className="d-mono d-small">
            {r}
          </text>
        </g>
      ))}
      <text x="20" y="232" className="d-text">每条 git 命令都显式指定 GIT_DIR、GIT_WORK_TREE、GIT_INDEX_FILE，</text>
      <text x="20" y="252" className="d-text">清空全局配置、关掉 hooks。commit 之间没有父子关系，</text>
      <text x="20" y="272" className="d-text">所以删掉旧的 ref，gc 就能把空间收回来。</text>
    </>
  )
}

/** Fig 7: undo only touches paths that differ between the two snapshots. */
export function DiffRestore() {
  const rows = [
    ["loop.zig", "MAX = 40", "MAX = 60", "改回 40", "ask"],
    ["out.txt", "不存在", "新建的", "删掉", "deny"],
    ["README.md", "一样", "一样", "不碰", "none"],
    ["notes.md", "你在第 2 轮前改的", "一样", "不碰", "none"],
  ] as const
  const cols = [20, 170, 360, 540]
  return (
    <>
      <text x={cols[0]} y="30" className="d-label-muted">文件</text>
      <text x={cols[1]} y="30" className="d-label-muted">目标快照（第 2 轮开始前）</text>
      <text x={cols[2]} y="30" className="d-label-muted">撤销前的快照</text>
      <text x={cols[3]} y="30" className="d-label-muted">撤销时做什么</text>
      {rows.map(([f, g, c, act, kind], i) => {
        const y = 46 + i * 46
        const changed = kind !== "none"
        return (
          <g key={f}>
            <rect x="12" y={y} width="688" height="38" rx="4" className={changed ? "d-module" : "d-box-dim"} />
            <text x={cols[0]! + 8} y={y + 24} className="d-mono-strong">
              {f}
            </text>
            <text x={cols[1]} y={y + 24} className="d-text">
              {g}
            </text>
            <text x={cols[2]} y={y + 24} className="d-text">
              {c}
            </text>
            <rect
              x={cols[3]! - 6}
              y={y + 7}
              width="100"
              height="24"
              rx="12"
              className={kind === "ask" ? "d-box-ask" : kind === "deny" ? "d-box-deny" : "d-box-dim"}
            />
            <text x={cols[3]! + 44} y={y + 24} textAnchor="middle" className={changed ? "d-text-strong" : "d-muted"}>
              {act}
            </text>
          </g>
        )
      })}
      <text x="20" y="248" className="d-muted">两个快照之间有差异的路径才会动；没变的连修改时间都不会变。</text>
    </>
  )
}

/** Fig 8: the five steps of an undo, and what happens if the daemon dies between them. */
export function CrashSteps() {
  const steps = ["① 保存现场", "② 写 pending.json", "③ 追加 undo 行", "④ 恢复文件和内核", "⑤ 删 pending.json"]
  return (
    <>
      {steps.map((s, i) => (
        <g key={s}>
          <rect x={20 + i * 138} y="70" width="124" height="52" rx="5" className={i === 2 ? "d-box-accent" : "d-box"} />
          <text x={82 + i * 138} y="101" textAnchor="middle" className="d-text-strong">
            {s}
          </text>
        </g>
      ))}
      <rect x="158" y="138" width="534" height="10" rx="5" className="d-box-accent" />
      <text x="425" y="168" textAnchor="middle" className="d-muted d-small">pending.json 存在的这段时间</text>

      <path d="M292 22 L284 42 L294 42 L286 62" className="d-line-deny" />
      <text x="300" y="36" className="d-text-deny">崩在这里</text>
      <text x="20" y="206" className="d-text-strong">崩在 ③ 之前</text>
      <text x="20" y="226" className="d-text">最后一行不是 undo：什么都没发生，</text>
      <text x="20" y="246" className="d-text">删掉 pending.json 就行。</text>

      <path d="M566 22 L558 42 L568 42 L560 62" className="d-line-deny" />
      <text x="574" y="36" className="d-text-deny">或这里</text>
      <text x="380" y="206" className="d-text-strong">崩在 ③ 之后</text>
      <text x="380" y="226" className="d-text">最后一行就是 undo：再做一遍 ④。</text>
      <text x="380" y="246" className="d-text">恢复是幂等的，做几遍结果都一样。</text>
    </>
  )
}
