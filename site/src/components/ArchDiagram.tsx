/** Zig clients connect to the pylond supervisor, which routes each root session to its own worker process. */
export function ArchDiagram() {
  const modules = [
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
      <svg className="diagram" viewBox="0 0 1040 650" role="img" aria-labelledby="arch-title arch-desc">
        <title id="arch-title">pylon 原生客户端、pylond supervisor、会话 worker、模型服务、MCP 与 Python 内核</title>
        <desc id="arch-desc">Zig CLI 和 native OpenTUI 经 Unix socket 连接 pylond supervisor。supervisor 持有 home 锁和 socket，把每个连接路由到根会话自己的 worker 进程。worker 内运行 engine 与 daemon server，按会话惰性启动 Python 3.12 内核，并调用模型服务和 MCP。一个 worker 崩溃不影响其他根会话，supervisor 负责重启与客户端重连。模块路径从 zig 目录开始。</desc>
        <defs>
          <marker id="arch-arrow" viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
            <path d="M0 0 10 5 0 10z" className="d-arrowhead" />
          </marker>
        </defs>

        {/* Native clients */}
        <rect x="24" y="232" width="180" height="174" rx="6" className="d-box d-box-shadow" />
        <rect x="16" y="224" width="180" height="174" rx="6" className="d-box" />
        <text x="30" y="252" className="d-title">本机客户端 · Zig</text>
        <text x="30" y="276" className="d-mono">CLI · native OpenTUI</text>
        <text x="30" y="299" className="d-mono">headless · ACP · RPC</text>
        <text x="30" y="322" className="d-mono">A2A · trace</text>
        <text x="30" y="351" className="d-muted d-small">会话可被多个客户端 attach</text>
        <text x="30" y="372" className="d-muted d-small">界面状态由各客户端维护</text>
        <line x1="196" y1="306" x2="252" y2="306" className="d-line" markerStart="url(#arch-arrow)" markerEnd="url(#arch-arrow)" />
        <text x="224" y="292" textAnchor="middle" className="d-label">NDJSON</text>
        <text x="224" y="328" textAnchor="middle" className="d-label-muted">Unix socket</text>

        {/* Supervisor owns the public socket and routes connections to workers. */}
        <rect x="256" y="232" width="152" height="174" rx="8" className="d-box d-box-main" />
        <text x="272" y="260" className="d-title">pylond supervisor</text>
        <text x="272" y="281" className="d-muted d-small">Zig 0.17.1</text>
        <text x="272" y="307" className="d-mono d-small">home 锁 · PID</text>
        <text x="272" y="329" className="d-mono d-small">客户端 socket</text>
        <text x="272" y="351" className="d-mono d-small">连接路由与转发</text>
        <text x="272" y="373" className="d-muted d-small">监督与重启 worker</text>
        <text x="332" y="438" textAnchor="middle" className="d-label-muted">不运行模型循环</text>
        <line x1="408" y1="306" x2="458" y2="306" className="d-line" markerEnd="url(#arch-arrow)" />
        <text x="433" y="292" textAnchor="middle" className="d-label">路由</text>
        <text x="433" y="328" textAnchor="middle" className="d-label-muted">换绑</text>

        {/* Worker A hosts one root session tree. */}
        <rect x="460" y="24" width="252" height="420" rx="8" className="d-box d-box-main" />
        <text x="476" y="52" className="d-title">worker · 根会话 A</text>
        <text x="476" y="72" className="d-muted d-small">Runtime · DaemonServer · 每根会话一个</text>
        {modules.map(([name, desc], i) => (
          <g key={name} transform={`translate(476 ${90 + i * 42})`}>
            <rect width="220" height="36" rx="4" className="d-module" />
            <text x="9" y="15" className="d-mono-strong">{name}</text>
            <text x="9" y="30" className="d-muted d-small">{desc}</text>
          </g>
        ))}

        {/* Worker B is isolated from A; a crash restarts only its root sessions. */}
        <rect x="460" y="470" width="252" height="150" rx="8" className="d-box" />
        <text x="476" y="498" className="d-title">worker · 根会话 B</text>
        <text x="476" y="522" className="d-muted d-small">独立会话树、子 Agent 与 Python 内核</text>
        <text x="476" y="546" className="d-mono d-small">每根会话只有一个写入者</text>
        <text x="476" y="572" className="d-muted d-small">崩溃按退避重启，从 journal 和</text>
        <text x="476" y="590" className="d-muted d-small">内核快照恢复，客户端自动重开</text>
        <path d="M332 406 V545 H454" className="d-line" fill="none" markerEnd="url(#arch-arrow)" />
        <text x="390" y="528" textAnchor="middle" className="d-label-muted">崩溃隔离</text>

        {/* Model services */}
        <rect x="792" y="24" width="228" height="110" rx="6" className="d-box" />
        <text x="808" y="51" className="d-title">模型服务</text>
        <text x="808" y="74" className="d-mono d-small">Responses · Messages</text>
        <text x="808" y="94" className="d-mono d-small">Chat Completions · Gemini</text>
        <text x="808" y="114" className="d-mono d-small">Bedrock ConverseStream</text>
        <path d="M712 86 H790" className="d-line" markerEnd="url(#arch-arrow)" />
        <text x="751" y="71" textAnchor="middle" className="d-label">HTTPS</text>
        <text x="751" y="107" textAnchor="middle" className="d-label-muted">流式 / WS</text>

        {/* MCP is outside the Python sandbox. */}
        <rect x="792" y="166" width="228" height="86" rx="6" className="d-box" />
        <text x="808" y="194" className="d-title">MCP 服务器</text>
        <text x="808" y="216" className="d-muted">外部进程或远程服务</text>
        <text x="808" y="236" className="d-muted d-small">连接信任与工具审批分别处理</text>
        <path d="M712 210 H790" className="d-line" markerStart="url(#arch-arrow)" markerEnd="url(#arch-arrow)" />
        <text x="751" y="194" textAnchor="middle" className="d-label">stdio / HTTP</text>

        {/* Kernel sandbox is conditional on mode and availability. */}
        <rect x="780" y="280" width="240" height="156" rx="8" className="d-sandbox" />
        <text x="794" y="301" className="d-label-accent">按模式与平台选择 OS 沙箱</text>
        <rect x="792" y="314" width="216" height="109" rx="6" className="d-box d-box-kernel" />
        <text x="808" y="341" className="d-title">Python 3.12 内核</text>
        <text x="808" y="363" className="d-mono d-small">runtime.py · 每会话惰性启动</text>
        <text x="808" y="386" className="d-muted d-small">worker 子进程 · 常驻变量</text>
        <text x="808" y="407" className="d-muted d-small">bwrap / Seatbelt / 无沙箱</text>
        <path d="M712 340 H790" className="d-line" markerEnd="url(#arch-arrow)" />
        <path d="M790 395 H712" className="d-line d-line-back" markerEnd="url(#arch-arrow)" />
        <text x="751" y="329" textAnchor="middle" className="d-label">exec</text>
        <text x="751" y="416" textAnchor="middle" className="d-label">host_call</text>

        {/* Local state */}
        <rect x="792" y="470" width="228" height="150" rx="6" className="d-box" />
        <text x="808" y="499" className="d-title">$PYLON_HOME</text>
        <text x="808" y="521" className="d-muted d-small">默认 ~/.pylon</text>
        <text x="808" y="541" className="d-mono d-small">sessions/&lt;id&gt;.jsonl</text>
        <text x="808" y="561" className="d-mono d-small">session-artifacts/&lt;id&gt;/</text>
        <text x="808" y="581" className="d-mono d-small">shadow/&lt;workspace hash&gt;.git</text>
        <text x="808" y="603" className="d-muted d-small">索引与配置在文件锁内更新</text>
        <path d="M712 560 H790" className="d-line" markerEnd="url(#arch-arrow)" />
        <text x="751" y="547" textAnchor="middle" className="d-label">日志与快照</text>
      </svg>
    </div>
  )
}
