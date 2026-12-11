import type { ReactNode } from "react"
import { ArchDiagram } from "../components/ArchDiagram"

const SECTIONS = [
  ["overview", "进程结构"],
  ["source", "源码地图"],
  ["loop", "Agent Loop"],
  ["hostcall", "一次 host call"],
  ["protocol", "协议"],
  ["kernel", "Python 内核"],
  ["permission", "权限与沙箱"],
  ["persistence", "持久化"],
  ["undo", "撤销与重做"],
  ["rlm", "子 Agent"],
  ["limits", "关键上限"],
  ["tests", "测试"],
] as const

const SOURCE: { path: string; role: string }[] = [
  { path: "zig/engine/agent/long_tasks.zig · quality_gate.zig · cron.zig", role: "目标预算、完成检查、定时提示" },
  { path: "zig/engine/agent/steering.zig · consult.zig", role: "回合内投递、后续队列与连接内的旁问" },
  { path: "zig/engine/session/journal.zig · messages.zig · archive.zig", role: "树形会话文件、跨压缩历史检索、导入导出会话" },
  { path: "python/ptc_worker/sdk/factory.py · factory_machine.py", role: "任务图校验、子任务调度、输入输出绑定" },
  { path: "zig/engine/extensibility/harness/context.zig · skills.zig · revisions.zig", role: "项目指令、技能发现、提案历史和回滚" },
  { path: "src/client/acp.ts · rpc-cli.ts · headless-cli.ts", role: "编辑器、协议转发和单回合脚本入口" },
  { path: "zig/engine/llm/anthropic.zig", role: "Messages 请求构造（含 ephemeral cache_control 断点）、流式内容与缓存用量解析" },
  { path: "zig/main.zig", role: "入口：参数、信号（TERM / INT / HUP 优雅退出）、有序关机" },
  { path: "zig/engine/runtime.zig", role: "进程级共享状态：配置（0600 落盘）、TaskGroup、各子系统" },
  { path: "zig/daemon/server.zig", role: "Unix socket、单实例检查、每连接有界发送队列 + writer 线程、命令路由" },
  { path: "zig/core/protocol/frames.zig", role: "NDJSON 信封、JsonObject 构建器、session id 校验" },
  { path: "zig/engine/session/session.zig", role: "Session：history、内核、取消令牌、seq、审批队列、事件发布" },
  { path: "zig/engine/session/journal.zig", role: "树形会话文件：解析、路径、追加、尾行修复" },
  { path: "zig/engine/session/rewind.zig", role: "turn、撤销 / 重做、pending.json 前滚" },
  { path: "zig/engine/session/shadow_git.zig", role: "工作区文件快照（独立 bare 仓库）" },
  { path: "zig/engine/session/store.zig · manager.zig", role: "目录布局、index.json；加载、创建、子会话、级联中断" },
  { path: "zig/engine/agent/loop.zig", role: "Agent loop、自动 / 手动 compact、/refine" },
  { path: "zig/engine/agent/reviewer.zig", role: "auto 模式的审查模型" },
  { path: "zig/engine/llm/responses.zig · sse.zig", role: "Responses API 流式客户端：按 call_id 收集并行调用、usage、可中断" },
  { path: "zig/engine/policy/policy.zig", role: "权限判定 + workspace 路径解析（含符号链接）" },
  { path: "zig/engine/policy/sandbox/sandbox.zig", role: "沙箱探测与 bwrap / Seatbelt 参数" },
  { path: "zig/engine/kernel/bridge.zig", role: "Python 内核进程管理与 RPC：崩溃重启、SIGINT 中断、快照与 revive" },
  { path: "zig/engine/kernel/tools.zig · shell.zig · diff.zig", role: "Host tool 实现、进程组 + 超时 + 输出上限的命令执行、unified diff" },
  { path: "zig/engine/agent/rlm/scheduler.zig", role: "子 Agent 与后台 shell 任务" },
  { path: "zig/engine/extensibility/harness/harness.zig", role: "system prompt、AGENTS.md / Memory / Skills、refine 提案" },
  { path: "python/ptc_worker/", role: "runtime.py（async REPL）、rpc.py、state.py（dill 快照）、sdk/" },
  { path: "src/", role: "OpenTUI 客户端：daemon-client、Timeline、审批弹窗、各类面板" },
]

const LIMITS: [string, string, string][] = [
  ["AUTO_COMPACT_BYTES", "400 KB", "超过即自动压缩上下文"],
  ["MAX_TOOL_OUTPUT", "24 KB", "单次 function_call_output 上限"],
  ["MAX_STREAM_BYTES", "16 KB", "每个 cell 每路输出回传给模型的上限"],
  ["MAX_HOST_CALLS", "16", "每个内核同时进行的 host call 线程"],
  ["MAX_PARALLEL_SUBAGENTS", "4", "全局并行子 Agent 数"],
  ["/rlm-max-depth", "0–8", "根会话共享的派生深度，默认 2"],
  ["MAX_REVIEW_BLOCKS", "3", "auto 模式连续拦截后改为询问用户"],
  ["MAX_QUEUE_BYTES", "64 MB", "单个客户端发送积压上限，超出即断开"],
  ["快照上限", "16 MB / 256 MB", "单变量 / 单次内核快照"],
  ["KEEP_KERNEL_TURNS", "20", "保留内核快照的最近 turn 数"],
  ["KEEP_FILE_TURNS", "50", "保留 shadow git ref 的最近 turn 数"],
  ["首次文件快照", "20,000 个 / 1 GB", "超过即对该工作区关闭文件快照"],
  ["MAX_SNAPSHOT_FILE_BYTES", "50 MB", "更大的文件写入 info/exclude"],
]

function scrollTo(id: string) {
  const smooth = !window.matchMedia("(prefers-reduced-motion: reduce)").matches
  document.getElementById(id)?.scrollIntoView({ behavior: smooth ? "smooth" : "auto", block: "start" })
}

function Section({ id, eyebrow, title, children }: { id: string; eyebrow: string; title: string; children: ReactNode }) {
  return (
    <section id={id} className="doc-section">
      <p className="eyebrow">{eyebrow}</p>
      <h2>{title}</h2>
      {children}
    </section>
  )
}

function Code({ children }: { children: string }) {
  return (
    <pre className="code">
      <code>{children}</code>
    </pre>
  )
}

export function Tech() {
  return (
    <div className="wrap doc">
      <header className="doc-head">
        <a className="back-link" href="#tech">
          ← 技术实现
        </a>
        <p className="eyebrow">技术速查</p>
        <h1>pylon 是怎么搭起来的</h1>
        <p className="lede">
          三个进程各管一层：TUI 只负责显示和输入；Zig 写的 <code>pylond</code> 持有会话、调用模型、执行权限判定；
          每个会话一个常驻 Python 内核，模型写的代码在里面运行，所有副作用经 RPC 回到 daemon 执行。
          脚本和编辑器也能连接同一个 daemon。各入口的执行过程见<a href="#tech/workflows/clients">脚本与编辑器接入</a>。
        </p>
      </header>

      <div className="doc-grid">
        <nav className="toc" aria-label="本页目录">
          <p className="toc-title">本页目录</p>
          <ol>
            {SECTIONS.map(([id, label]) => (
              <li key={id}>
                <button type="button" onClick={() => scrollTo(id)}>
                  {label}
                </button>
              </li>
            ))}
          </ol>
        </nav>

        <div className="doc-body">
          <Section id="overview" eyebrow="01 · 总览" title="进程结构">
            <ArchDiagram />
            <ul className="bullets">
              <li>
                <strong>每个会话一个 Python 内核</strong>，进程组独立：终端里的 ^C 不会波及它，停止时整组 kill。内核惰性启动，崩溃后下次执行自动重启，并发出 <code>ptc.kernel_started{"{restarted:true}"}</code>，stderr 尾部附在失败结果里。
              </li>
              <li>
                <strong>线程模型</strong>：每个连接一个 reader 线程和一个 writer 线程，每个 turn 一个线程，每个 host call 一个线程（每个内核最多 16 个），全部由 <code>TaskGroup</code> 追踪，关机时统一 join。广播只把帧放进客户端队列，不在锁内做网络 I/O。
              </li>
              <li>
                <strong>关机顺序</strong>：停止 accept → 断开客户端 → 中断所有会话（中止 LLM 流、拒绝待审批、取消 host call）→ kill 后台任务 → 停止内核 → join 所有线程 → 释放。
              </li>
              <li>
                <strong>单实例</strong>：<code>~/.pylon/pylond.sock</code>（0600）上已有存活的 daemon 时拒绝启动；TUI 连不上时会自己拉起 <code>zig-out/bin/pylond</code>。
              </li>
            </ul>
          </Section>

          <Section id="source" eyebrow="02 · 代码" title="源码地图">
            <div className="table-scroll">
              <table className="data">
                <thead>
                  <tr>
                    <th>路径</th>
                    <th>职责</th>
                  </tr>
                </thead>
                <tbody>
                  {SOURCE.map((s) => (
                    <tr key={s.path}>
                      <td className="mono nowrap">{s.path}</td>
                      <td>{s.role}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </Section>

          <Section id="loop" eyebrow="03 · agent/loop.zig" title="Agent Loop">
            <p>
              模型 → <code>python_repl</code> 调用 → 执行结果作为 <code>function_call_output</code> 回传 → 模型 ……
              直到模型不再调用工具。对话历史由 daemon 自己维护。使用 Responses 时，请求带 <code>store:false</code>，不依赖{" "}
              <code>previous_response_id</code>，所以能真正压缩和撤销。
            </p>
            <ol className="numbered">
              <li>写入 <code>user.message</code> 事件，把 user item 追加到 history。</li>
              <li>history 超过 400KB 时先自动 compact（摘要置顶活跃约束，早期原文可用 <code>harness.search_history</code> 检索）。</li>
              <li>
                首次组装出 AGENTS.md + Memory + Skills/Agents/MCP 索引 + 权限模式说明后，在当前压缩窗口内冻结前缀以保住提示词缓存；窗口中途变化追加为尾部{" "}
                <code>developer</code> 通知，发起流式请求（Responses 使用 <code>parallel_tool_calls:true</code>）。
              </li>
              <li>文本和推理增量实时推送；最终文本写入 history，发出 <code>llm.text_done</code> 和 <code>llm.usage</code>。</li>
              <li>
                所有 function call 先写入 history，再逐个执行并写入对应输出。中断时剩余调用写入“未执行”输出，保证每个调用都有配对。
              </li>
              <li>本步还有工具调用就回到第 2 步。模型结束工具调用、用户中断或请求失败时，本轮结束。</li>
            </ol>
            <h3>中断（Esc / stream.interrupt）</h3>
            <p>
              触发取消令牌（shutdown LLM socket）→ 向内核发 SIGINT，变成 <code>KeyboardInterrupt</code>，同步 host call
              在等待时也能被打断 → 取消该内核所有进行中的 host call，kill 其 shell 进程组 → 唤醒审批等待 → 级联到前台子 Agent。
              同一会话同一时刻只允许一个 turn、compact 或 refine（<code>Session.tryBegin</code>）。
            </p>
          </Section>

          <Section id="hostcall" eyebrow="04 · ptc/" title="一次 host call 的路径">
            <p>以 ask 模式下模型调用 <code>edit.replace(...)</code> 为例：</p>
            <ol className="numbered">
              <li>模型返回 <code>python_repl</code> 调用，daemon 把代码作为 <code>exec</code> 帧发给内核。</li>
              <li>内核执行到 <code>edit.replace</code>，SDK 发出上行 <code>host_call</code> 帧并阻塞当前 cell。</li>
              <li>
                <code>bridge.zig</code> 为这次调用起一个线程，交给 <code>tools.zig</code>：先做 workspace 路径解析，再走{" "}
                <code>Policy.check(effect, inside_workspace, command)</code>。
              </li>
              <li>判定为 ask：计算 unified diff，发 <code>approval.request</code> 给所有 attach 的 TUI，线程等待。</li>
              <li>
                用户选择后收到 <code>approval.resolve</code>。拒绝时理由作为 <code>HostCallError</code> 抛回 Python；允许时检查文件在审批期间是否被改过，再用临时文件 + rename 原子写入。
              </li>
              <li>
                结果以 <code>host_result</code> 帧回到内核，cell 继续运行；cell 结束后 <code>exec_result</code> 变成{" "}
                <code>function_call_output</code>。
              </li>
            </ol>
          </Section>

          <Section id="protocol" eyebrow="05 · protocol/frames.zig" title="协议">
            <p>
              TUI 与 daemon 之间、daemon 与 Python 内核之间都是换行分隔的 JSON。客户端帧格式统一为{" "}
              <code>{"{type, session_id, seq, payload}"}</code>。<code>seq</code> 按会话递增，落盘事件的 seq 就是它在会话文件里的
              entry id；不属于事件流的直接回复使用 <code>seq: 0</code>。
            </p>
            <div className="split">
              <div>
                <h3>命令（TUI → daemon）</h3>
                <Code>{`session.create / attach / list
session.undo / redo · turn.list
prompt.submit {text}
stream.interrupt
approval.resolve {call_id, decision, feedback?}
mode.set {mode}
vars.request · bg.list · bg.kill
compact.run · refine.run · refine.apply {id}
config.get · config.set`}</Code>
              </div>
              <div>
                <h3>事件（daemon → TUI）</h3>
                <Code>{`session.attached → 回放 → session.snapshot
user.message
llm.reasoning_delta/done · llm.text_delta/done
llm.usage
ptc.exec_start · ptc.stdout_delta · ptc.exec_end
ptc.kernel_started
approval.request / resolved
rlm.tree_update · rlm.child_event
bg.task_update / done
compact.summary · mode.changed · system.notice`}</Code>
              </div>
            </div>
            <p>
              <strong>Attach 语义</strong>：在会话事件锁内完成“订阅 + 回放当前路径上的事件”，客户端恰好收到每个事件一次且按序；之后补发快照、仍待处理的审批、子 Agent 树和后台任务。审批请求不落盘，所以不会回放出过期弹窗。
            </p>
          </Section>

          <Section id="kernel" eyebrow="06 · python/ptc_worker" title="Python 内核">
            <ul className="bullets">
              <li>
                <strong>协议隔离</strong>：启动时把协议管道 dup 到私有 fd，fd 0 指向 <code>/dev/null</code>，fd 1 重定向到 fd 2。用户代码或子进程写 stdout 不会破坏协议帧，读 stdin 也不会抢走帧。子进程写到 fd 2 的输出每个 cell 最多保留 16KB，作为 <code>subprocess_output</code> 返回。
              </li>
              <li>
                <strong>RPC</strong>：下行 <code>exec</code> / <code>interrupt</code> / <code>inspect_vars</code> / <code>shutdown</code> /{" "}
                <code>host_result</code>；上行 <code>ready</code> / <code>stream</code> / <code>exec_result</code> /{" "}
                <code>vars_snapshot</code> / <code>host_call</code> / <code>host_cancel</code>。
              </li>
              <li>
                <strong>中断</strong>：daemon 先发 SIGINT，再发带 exec id 的 <code>interrupt</code> 帧。内核空闲时 SIGINT 会被忽略，这个帧保证排队中的 cell 被跳过、信号丢失时重发。
              </li>
              <li>
                <strong>Host SDK</strong>：预导入到命名空间，同步方法用 <code>host_call_sync</code>，<code>rlm.*</code> 是 async。
              </li>
            </ul>
            <Code>{`fs.read(path, start_line=None, end_line=None) · fs.list · fs.exists · fs.write
edit.replace(path, old, new, replace_all=False) · edit.create(path, content)
search.glob(pattern) · search.rg(query, path=".")
sh.run(cmd, cwd=None, timeout=120, escalate=False, justification=None)
sh.bg(cmd, ...) · sh.bg_status(id)
await rlm.gather([task, ...]) · await rlm.spawn(task, background=True) · await rlm.wait(id)
harness.list_skills() · harness.load_skill(name) · harness.read_memory()`}</Code>
          </Section>

          <Section id="permission" eyebrow="07 · policy / sandbox / reviewer" title="权限与沙箱">
            <ul className="bullets">
              <li>
                <strong>Linux · bubblewrap</strong>：<code>--ro-bind / /</code>、<code>--unshare-net</code>，/tmp 与工作区 <code>--bind</code>，
                <code>.git</code> 再 <code>--ro-bind</code>。挂载顺序保证后者覆盖前者，工作区在 /tmp 下也成立。
              </li>
              <li>
                <strong>macOS · sandbox-exec</strong>：Seatbelt 规则先 <code>deny file-write*</code>，再放行 /tmp 和工作区，再拒绝 <code>.git</code>；
                <code>deny network*</code>。
              </li>
              <li>
                可写根只取自 daemon 的工作区，从不取自模型传入的 <code>cwd</code>；<code>cwd</code> 在工作区外的命令按沙箱外处理。内核的快照目录{" "}
                <code>session-artifacts/&lt;id&gt;/</code> 额外可写。
              </li>
              <li>
                启动时探测一次沙箱（<code>PYLON_SANDBOX=off</code> 视为不可用）。不可用时 plan / ask / auto_edit 下每个 cell 都要用户批准，system prompt 也如实告诉模型。
              </li>
              <li>
                切换模式导致沙箱配置变化时，内核在下一个 cell 前重启：先写快照，再以新配置启动并恢复变量。
              </li>
              <li>
                <strong>路径 jail</strong>：先按词法解析，再对最深的已存在祖先目录做 <code>realpath</code>，防止通过工作区内的符号链接逃逸。
              </li>
              <li>
                <strong>审查模型（auto）</strong>：只看到用户自己最近的消息和待执行的 cell，不看 assistant 文字和工具输出，避免被说服或被注入。返回{" "}
                <code>{`{"decision":"allow"|"block","reason"}`}</code>；拦截理由作为 cell 结果交回模型。连续 3 次拦截，或审查调用失败、回复无法解析时，改为询问用户。
              </li>
            </ul>
          </Section>

          <Section id="persistence" eyebrow="08 · session/" title="持久化">
            <p>
              原则：<strong>日志负责“发生了什么”，快照负责“能回到哪里”。</strong>LLM 输出不确定、工具有副作用，所以永远不靠重放代码恢复状态。存储结构参考
              prime-agent：每个会话一个树形、只追加的 JSONL 文件。
            </p>
            <Code>{`~/.pylon/                              0700
├── pylond.sock · pylond.sock.pid
├── config.json                        0600  base_url / api_key / model
├── memory.md                          用户级 Memory
├── sessions/
│   ├── <id>.jsonl                     树形会话文件
│   └── index.json                     根会话索引，可从会话文件重建
├── session-artifacts/<id>/
│   ├── kernel-state.dill · .json      最新内核快照，revive 读它
│   ├── kernel/<entry>.dill · .json    turn 开始时保留的快照
│   ├── long-tasks.json                目标预算、调度和验收结果
│   ├── refinements/<id>.json          已批准的提案修订
│   ├── pending.json                   进行中的撤销 / 重做
│   ├── rlm/<child>.jsonl              子会话文件
│   └── bg-N.log                       后台 shell 输出
└── shadow/<sha256(ws)[0..16]>.git     工作区文件快照`}</Code>
            <h3>会话文件</h3>
            <p>
              首行 header，之后每行一个带 <code>id</code> / <code>parent_id</code> 的 entry，构成一棵树。leaf 是文件最后一条 entry，新 entry 总是挂在 leaf 下。
              路径 = 从 leaf 沿 <code>parent_id</code> 回到根；因为父节点总比子节点先写，顺序读一遍文件就能得到有序路径。
            </p>
            <div className="table-scroll">
              <table className="data">
                <thead>
                  <tr>
                    <th>type</th>
                    <th>内容</th>
                    <th>进入模型上下文</th>
                  </tr>
                </thead>
                <tbody>
                  <tr>
                    <td className="mono">item</td>
                    <td>模型历史条目，可包含 Messages 原生内容块</td>
                    <td>是</td>
                  </tr>
                  <tr>
                    <td className="mono">event</td>
                    <td>UI 帧，attach 时回放</td>
                    <td>否</td>
                  </tr>
                  <tr>
                    <td className="mono">turn</td>
                    <td>一轮的起点：shadow git commit、是否有内核快照</td>
                    <td>否</td>
                  </tr>
                  <tr>
                    <td className="mono">compaction</td>
                    <td>摘要，替换此前的全部内容</td>
                    <td>以摘要形式</td>
                  </tr>
                  <tr>
                    <td className="mono">undo · redo</td>
                    <td>目标 turn、来源 leaf、文件快照、给模型的说明</td>
                    <td>说明作为一条消息</td>
                  </tr>
                  <tr>
                    <td className="mono">session_info · usage</td>
                    <td>标题、模式；token 用量</td>
                    <td>否</td>
                  </tr>
                </tbody>
              </table>
            </div>
            <p>
              每条 entry 一次 <code>write</code>，不 fsync；daemon 崩溃最多丢正在写的那一行，加载时截掉不完整的尾行。这是唯一会改写会话文件的情况。
            </p>
            <h3>内核快照</h3>
            <ul className="bullets">
              <li>
                格式：magic 头，之后每个变量一条记录 <code>u32 名字长度 · 名字 · u64 blob 长度 · dill blob</code>，流式写入，<code>dill.settings["recurse"] = True</code>。
              </li>
              <li>逐变量序列化，失败或超限只跳过自己并记入清单的 <code>skipped</code>；下划线开头的名字和 SDK 对象不参与。</li>
              <li>payload 与清单各写一个临时文件，两个都写完后才依次 <code>os.replace</code>。</li>
              <li>
                turn 结束且本轮执行过 Python 时异步拍快照；turn 开始时把 <code>kernel-state.*</code> 硬链接为 <code>kernel/&lt;turn_id&gt;.*</code>，不复制数据。
              </li>
              <li>恢复时文件句柄还原成占位对象，避免 dill 以 "w" 重新打开而清空用户文件。同一快照连续恢复失败 2 次后放弃并告知。</li>
            </ul>
            <h3>Shadow git</h3>
            <p>
              每个工作区一个 bare 仓库，每个会话一个独立 index。只用 plumbing 命令，不动 HEAD，不触发 hooks，显式隔离用户的 git 配置：
            </p>
            <Code>{`GIT_DIR=<shadow>.git GIT_WORK_TREE=<workspace> GIT_INDEX_FILE=<shadow>.git/index-<session>
GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL=/dev/null GIT_TERMINAL_PROMPT=0

git add -A
tree=$(git write-tree)
commit=$(git commit-tree $tree -m "pylon <session_id> <entry_id>")
git update-ref refs/pylon/<session_id>/<entry_id> $commit`}</Code>
            <p>
              commit 不带父节点，每个快照只靠自己的 ref 可达，删掉 ref 后 gc 才能真正回收。gc 用 <code>--auto --prune=1.hour.ago</code>，绝不 <code>--prune=now</code>，避免删掉其他会话刚写入、尚未建 ref 的对象。
            </p>
          </Section>

          <Section id="undo" eyebrow="09 · session/rewind.zig" title="撤销与重做">
            <p>
              原子单元是 turn。一次撤销把对话、时间线、内核、文件一起移到目标 turn 开始之前；某一部分做不到时在结果里报告，不静默。
            </p>
            <ol className="numbered">
              <li>
                <strong>保存现场</strong>：预分配 undo entry 的 id U；shadow git 快照得到 commit C；内核补拍快照并保留为{" "}
                <code>kernel/&lt;U&gt;.*</code>。
              </li>
              <li>
                <strong>写意图</strong>：原子写 <code>pending.json</code>。
              </li>
              <li>
                <strong>提交</strong>：追加 undo entry，挂在目标 turn T 的父节点下，记下 <code>from_leaf</code>。它成为新的 leaf。
              </li>
              <li>
                <strong>恢复</strong>：文件只恢复 <code>git diff --name-only T.files C</code> 列出的路径；内核停止，用 <code>kernel/&lt;T&gt;.*</code>{" "}
                覆盖 <code>kernel-state.*</code>，下次执行时惰性 revive。
              </li>
              <li>
                <strong>收尾</strong>：删除 <code>pending.json</code>，重建上下文，向所有客户端重放。
              </li>
            </ol>
            <p>
              重做不需要单独的栈：从 leaf 往上跳过 redo entry，遇到 undo entry 就能重做到它的 <code>from_leaf</code>。新的 prompt 挂在 undo 之下，重做自然失效。
              daemon 在提交之后、恢复完成之前崩溃时，下次加载看到 <code>pending.json</code> 且 leaf 正是它记录的 entry，就重新执行恢复步骤；文件按 commit checkout、快照整份覆盖，重复执行结果不变。
            </p>
          </Section>

          <Section id="rlm" eyebrow="10 · rlm/scheduler.zig" title="子 Agent 与后台任务">
            <ul className="bullets">
              <li>每个子 Agent 是一个子会话（id 形如 <code>&lt;root&gt;-subXXXX</code>），运行完整的 agent loop，结果为其最终回答；结束后停止其内核。</li>
              <li>全局最多 4 个子 Agent 并行。根会话的递归深度默认为 2，可用 <code>/rlm-max-depth</code> 在 0 到 8 之间调整。子 Agent 共享根会话的 policy 和审批队列，审批弹窗出现在根会话。</li>
              <li>
                <code>rlm.gather</code> 阻塞等待全部完成；<code>rlm.spawn(background=True)</code> 立即返回，<code>rlm.wait(id)</code> 取结果，完成时发出{" "}
                <code>bg.task_done</code>。
              </li>
              <li>
                可通过 <code>/subagent-model</code>、Agent frontmatter 的 <code>model</code> 或 <code>rlm.spawn(..., model=...)</code> 把子任务和后台压缩路由到轻模型；超长返回采用头尾截断并提示通过 <code>rlm.messages</code> 取回全文。
              </li>
              <li>
                <code>bg.kill</code>：子 Agent → 中断子会话；shell → kill 进程组。子会话文件写在父会话的 <code>session-artifacts/&lt;parent&gt;/rlm/</code> 下。
              </li>
            </ul>
          </Section>

          <Section id="limits" eyebrow="11 · 常量" title="关键上限">
            <div className="table-scroll">
              <table className="data">
                <thead>
                  <tr>
                    <th>名称</th>
                    <th className="num">值</th>
                    <th>作用</th>
                  </tr>
                </thead>
                <tbody>
                  {LIMITS.map(([k, v, d]) => (
                    <tr key={k}>
                      <td className="mono nowrap">{k}</td>
                      <td className="num nowrap">{v}</td>
                      <td>{d}</td>
                    </tr>
                  ))}
                </tbody>
              </table>
            </div>
          </Section>

          <Section id="tests" eyebrow="12 · 验证" title="测试">
            <Code>{`bun run build:zig   # 先构建 zig/zig-out/bin/pylond
bun run test:zig    # Zig 单元测试：diff、policy、glob、store、SSE 收集器、进程组超时
bun run test:py     # Python 内核：REPL 回显、SIGINT 中断、host call 取消、变量快照
bun test            # 端到端 + UI 布局
bun run typecheck`}</Code>
            <p>
              端到端测试用 <code>Bun.serve</code> 模拟 Responses API 和 Anthropic Messages，覆盖 agent loop、多轮历史、并行调用、中断、审批与权限、RLM、会话隔离、内核崩溃恢复、compact、refine、clear、单实例检查和 SIGTERM 关机。
            </p>
          </Section>
        </div>
      </div>
    </div>
  )
}
