/** Zig clients connect to pylond, which owns providers, MCP, Python kernels and local state. */
export function ArchDiagram() {
  const modules = [
    ["daemon/server", "socket、收发线程、命令路由"],
    ["engine/session", "回合控制、上下文、日志与审批"],
    ["engine/agent", "模型循环、目标、压缩与验收"],
    ["engine/llm", "provider 适配、用量、重试"],
    ["engine/policy", "权限判定、路径解析、沙箱"],
    ["engine/kernel", "Python RPC 与 Host SDK"],
    ["engine/agent/rlm", "子 Agent 调度、消息与后台任务"],
    ["engine/extensibility", "项目指令、Skills、Hooks、Plugins"],
    ["engine/mcp", "连接、工具发现、信任与调用"],
  ]
  return (
    <div className="diagram-scroll">
      <svg className="diagram" viewBox="0 0 960 620" role="img" aria-labelledby="arch-title arch-desc">
        <title id="arch-title">pylon 原生客户端、daemon、模型服务、MCP 与 Python 内核</title>
        <desc id="arch-desc">Zig CLI 和 native OpenTUI 经 Unix socket 连接 pylond。daemon 持有会话与状态，调用模型和外部 MCP，按会话惰性启动 Python 3.12。Python 是否使用 bubblewrap 或 Seatbelt 取决于模式和平台探测。MCP 位于 Python 沙箱之外。模块路径从 zig 目录开始。</desc>
        <defs>
          <marker id="arch-arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
            <path d="M0 0 10 5 0 10z" className="d-arrowhead" />
          </marker>
        </defs>

        {/* Native clients */}
        <rect x="24" y="220" width="196" height="174" rx="6" className="d-box d-box-shadow" />
        <rect x="16" y="212" width="196" height="174" rx="6" className="d-box" />
        <text x="32" y="240" className="d-title">本机客户端 · Zig</text>
        <text x="32" y="264" className="d-mono">CLI · native OpenTUI</text>
        <text x="32" y="287" className="d-mono">headless · ACP · RPC</text>
        <text x="32" y="310" className="d-mono">A2A · trace</text>
        <text x="32" y="339" className="d-muted">会话可被多个客户端 attach</text>
        <text x="32" y="360" className="d-muted">界面状态由各客户端维护</text>
        <line x1="220" y1="294" x2="306" y2="294" className="d-line" markerStart="url(#arch-arrow)" markerEnd="url(#arch-arrow)" />
        <text x="263" y="280" textAnchor="middle" className="d-label">NDJSON</text>
        <text x="263" y="316" textAnchor="middle" className="d-label-muted">Unix socket</text>

        {/* Daemon modules use separate lines for readable names and descriptions. */}
        <rect x="310" y="24" width="324" height="570" rx="8" className="d-box d-box-main" />
        <text x="330" y="56" className="d-title">pylond</text>
        <text x="402" y="56" className="d-mono">Zig 0.17.1 守护进程</text>
        <text x="330" y="77" className="d-muted d-small">模块路径以 zig/ 为根</text>
        {modules.map(([name, desc], i) => (
          <g key={name} transform={`translate(330 ${92 + i * 54})`}>
            <rect width="284" height="47" rx="4" className="d-module" />
            <text x="10" y="19" className="d-mono-strong">{name}</text>
            <text x="10" y="37" className="d-muted d-small">{desc}</text>
          </g>
        ))}

        {/* Model services */}
        <rect x="738" y="24" width="206" height="112" rx="6" className="d-box" />
        <text x="754" y="51" className="d-title">模型服务</text>
        <text x="754" y="74" className="d-mono d-small">Responses · Messages</text>
        <text x="754" y="94" className="d-mono d-small">Chat Completions · Gemini</text>
        <text x="754" y="114" className="d-mono d-small">Bedrock ConverseStream</text>
        <path d="M634 80 H736" className="d-line" markerEnd="url(#arch-arrow)" />
        <text x="686" y="65" textAnchor="middle" className="d-label">HTTPS</text>
        <text x="686" y="101" textAnchor="middle" className="d-label-muted">流式 / WS</text>

        {/* MCP is outside the Python sandbox. */}
        <rect x="738" y="166" width="206" height="86" rx="6" className="d-box" />
        <text x="754" y="194" className="d-title">MCP 服务器</text>
        <text x="754" y="216" className="d-muted">外部进程或远程服务</text>
        <text x="754" y="236" className="d-muted d-small">连接信任与工具审批分别处理</text>
        <path d="M634 210 H736" className="d-line" markerStart="url(#arch-arrow)" markerEnd="url(#arch-arrow)" />
        <text x="686" y="194" textAnchor="middle" className="d-label">stdio / HTTP</text>

        {/* Kernel sandbox is conditional on mode and availability. */}
        <rect x="726" y="280" width="230" height="156" rx="8" className="d-sandbox" />
        <text x="740" y="301" className="d-label-accent">按模式与平台选择 OS 沙箱</text>
        <rect x="738" y="314" width="206" height="109" rx="6" className="d-box d-box-kernel" />
        <text x="754" y="341" className="d-title">Python 3.12 内核</text>
        <text x="754" y="363" className="d-mono d-small">runtime.py · 每会话惰性启动</text>
        <text x="754" y="386" className="d-muted d-small">常驻变量、async REPL、SDK</text>
        <text x="754" y="407" className="d-muted d-small">bwrap / Seatbelt / 无沙箱</text>
        <path d="M634 340 H736" className="d-line" markerEnd="url(#arch-arrow)" />
        <path d="M736 395 H634" className="d-line d-line-back" markerEnd="url(#arch-arrow)" />
        <text x="686" y="329" textAnchor="middle" className="d-label">exec</text>
        <text x="686" y="416" textAnchor="middle" className="d-label">host_call</text>

        {/* Local state */}
        <rect x="738" y="470" width="206" height="124" rx="6" className="d-box" />
        <text x="754" y="499" className="d-title">$PYLON_HOME</text>
        <text x="754" y="521" className="d-muted d-small">默认 ~/.pylon</text>
        <text x="754" y="541" className="d-mono d-small">sessions/&lt;id&gt;.jsonl</text>
        <text x="754" y="561" className="d-mono d-small">session-artifacts/&lt;id&gt;/</text>
        <text x="754" y="581" className="d-mono d-small">shadow/&lt;workspace hash&gt;.git</text>
        <path d="M634 534 H736" className="d-line" markerEnd="url(#arch-arrow)" />
        <text x="686" y="521" textAnchor="middle" className="d-label">日志与快照</text>
      </svg>
    </div>
  )
}
