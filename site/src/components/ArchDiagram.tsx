/** Process diagram: TUI clients ⇄ pylond ⇄ (LLM, per-session Python kernel inside the OS sandbox, ~/.pylon). */
export function ArchDiagram() {
  const modules = [
    ["daemon/server", "socket、收发线程、路由"],
    ["session/*", "会话、树形日志、撤销、shadow git"],
    ["agent/loop", "agent loop、compact、refine"],
    ["llm/responses", "Responses API 流式客户端"],
    ["policy + sandbox", "权限门、路径 jail、沙箱参数"],
    ["ptc/bridge + tools", "内核 RPC、工具实现"],
    ["rlm/scheduler", "子 Agent、后台 shell"],
    ["harness", "AGENTS.md、Memory、Skills"],
  ]
  return (
    <div className="diagram-scroll">
      <svg className="diagram" viewBox="0 0 960 440" role="img" aria-labelledby="arch-title">
        <title id="arch-title">pylon 进程结构：TUI 通过 Unix socket 连接 pylond，pylond 调用 LLM、驱动沙箱里的 Python 内核并写入 ~/.pylon</title>
        <defs>
          <marker id="arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
            <path d="M0 0 10 5 0 10z" className="d-arrowhead" />
          </marker>
        </defs>

        {/* TUI clients */}
        <rect x="24" y="178" width="196" height="104" rx="6" className="d-box d-box-shadow" />
        <rect x="16" y="170" width="196" height="104" rx="6" className="d-box" />
        <text x="32" y="200" className="d-title">TUI 客户端</text>
        <text x="32" y="222" className="d-mono">Bun · OpenTUI · React</text>
        <text x="32" y="246" className="d-muted">可以有多个同时 attach，</text>
        <text x="32" y="264" className="d-muted">也可以随时 detach</text>

        {/* socket link */}
        <line x1="220" y1="222" x2="306" y2="222" className="d-line" markerStart="url(#arrow)" markerEnd="url(#arrow)" />
        <text x="263" y="210" textAnchor="middle" className="d-label">NDJSON</text>
        <text x="263" y="244" textAnchor="middle" className="d-label-muted">Unix socket</text>

        {/* pylond */}
        <rect x="310" y="24" width="324" height="392" rx="8" className="d-box d-box-main" />
        <text x="330" y="56" className="d-title">pylond</text>
        <text x="402" y="56" className="d-mono">Zig 0.16 守护进程</text>
        {modules.map(([name, desc], i) => (
          <g key={name} transform={`translate(330 ${76 + i * 41})`}>
            <rect width="284" height="34" rx="4" className="d-module" />
            <text x="10" y="21" className="d-mono-strong">
              {name}
            </text>
            <text x="274" y="21" textAnchor="end" className="d-muted d-small">
              {desc}
            </text>
          </g>
        ))}

        {/* LLM */}
        <rect x="738" y="24" width="206" height="84" rx="6" className="d-box" />
        <text x="754" y="54" className="d-title">LLM</text>
        <text x="754" y="76" className="d-mono">Responses API</text>
        <text x="754" y="95" className="d-muted d-small">store:false，历史由 daemon 维护</text>
        <path d="M634 66 H736" className="d-line" markerEnd="url(#arrow)" />
        <text x="686" y="56" textAnchor="middle" className="d-label">HTTPS · SSE</text>

        {/* sandbox + kernel */}
        <rect x="726" y="140" width="230" height="140" rx="8" className="d-sandbox" />
        <text x="740" y="160" className="d-label-accent">bwrap / Seatbelt 沙箱</text>
        <rect x="738" y="172" width="206" height="96" rx="6" className="d-box d-box-kernel" />
        <text x="754" y="198" className="d-title">Python 内核</text>
        <text x="754" y="220" className="d-mono">runtime.py · 每会话一个</text>
        <text x="754" y="242" className="d-muted d-small">fs · edit · search · sh</text>
        <text x="754" y="258" className="d-muted d-small">rlm · harness（host SDK）</text>
        <path d="M634 200 H736" className="d-line" markerEnd="url(#arrow)" />
        <path d="M736 236 H634" className="d-line d-line-back" markerEnd="url(#arrow)" />
        <text x="686" y="190" textAnchor="middle" className="d-label">exec</text>
        <text x="686" y="256" textAnchor="middle" className="d-label">host_call</text>

        {/* storage */}
        <rect x="738" y="312" width="206" height="104" rx="6" className="d-box" />
        <text x="754" y="340" className="d-title">~/.pylon</text>
        <text x="754" y="362" className="d-mono d-small">sessions/&lt;id&gt;.jsonl</text>
        <text x="754" y="380" className="d-mono d-small">session-artifacts/&lt;id&gt;/</text>
        <text x="754" y="398" className="d-mono d-small">shadow/&lt;ws&gt;.git</text>
        <path d="M634 364 H736" className="d-line" markerEnd="url(#arrow)" />
        <text x="686" y="354" textAnchor="middle" className="d-label">只追加</text>
      </svg>
    </div>
  )
}
