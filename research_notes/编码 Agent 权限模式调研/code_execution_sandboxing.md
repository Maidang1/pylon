# Permissions and Sandboxing for Code-as-Action Agents (late 2026)

Scope: how agents whose main action is running model-written code (CodeAct, programmatic tool calling) gate permissions and isolate execution, plus the OS mechanisms a local Linux/macOS agent like pylon could use. Pylon's current setup: a persistent Python REPL kernel, with host tools (fs.read/write, sh.run) exposed as SDK functions behind an approval gate, but raw `open()`/`subprocess`/`os.remove` bypass that gate.

Research date: 2026-12-01. Every claim has a URL. Inferences are marked separately.

---

## 1. Anthropic programmatic tool calling (PTC) and "code execution with MCP": where code runs and how in-code tool calls are gated

### Takeaway
Anthropic runs model code in its own sandboxed container. When that code calls one of *your* tools, execution pauses and your client gets an ordinary `tool_use` block (with a `caller` field), so you can gate it like any other tool call. Anthropic's own docs say that running such code on your own machine without a sandbox means "Runs untrusted code outside of a sandbox". A self-hosted version needs a sandbox plus an IPC protocol that sends tool calls outside it. That is exactly pylon's design question.

### Cited Findings
- **Execution flow:** Claude writes Python that calls tools as functions and runs it "in a sandboxed container through code execution". "When a tool function is called, code execution pauses and the API returns a `tool_use` block". The client supplies the result and the code continues. Intermediate results don't enter Claude's context. — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **Tools inside the code** are exposed as async Python functions that take one dict and return a string. Claude can run them in parallel with `asyncio.gather` and top-level `await`, which closely matches pylon's async REPL SDK design. — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **Opt-in per tool:** `allowed_callers: ["code_execution_20260120"]` on a tool definition makes it callable from code. Each `tool_use` block has a `caller` field (`{"type":"direct"}` or the code-execution caller) so the client can tell the two apart. — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **`allowed_callers` is not a security boundary:** it "is not a hard API-level block on direct calls … Do not rely on `allowed_callers` as a security boundary." — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **Timeout on pending calls:** a pending programmatic tool call times out after about 4 minutes and raises `TimeoutError` inside the code. Containers are checkpointed after about 5 minutes idle and expire after 30 days. — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **Anthropic's three implementation options:**
  - (a) *Client-side direct execution*. Disadvantages: "Runs untrusted code outside of a sandbox" and "Tool calls can be vectors for code injection".
  - (b) *Self-managed sandboxed execution*: "code runs in a sandboxed container with security restrictions (for example, no network egress). If your tools require external resources, you'll need a protocol for running tool calls outside the sandbox". Disadvantages: "Complex to build and maintain" and "Requires managing both infrastructure and inter-process communication".
  - (c) *Anthropic-managed*.
  
  — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **The "Code execution with MCP" post** presents MCP servers as code modules (e.g. a `./servers/` file tree) that agent code imports. It says "Running agent-generated code requires a secure execution environment" with sandboxing, resource limits and monitoring. It also describes the MCP client tokenizing PII before it reaches the model (placeholders such as `[EMAIL_1]`) and swapping real values back in when calling downstream tools, which allows "deterministic security rules, choosing where data can flow to and from." It doesn't specify a per-call approval model. — [Anthropic Engineering: Code execution with MCP](https://www.anthropic.com/engineering/code-execution-with-mcp)
- **Retention:** PTC uses the code-execution containers, and container data is kept for up to 30 days. — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)

### Inferences
- Pylon is currently option (a), "client-side direct execution", which Anthropic explicitly marks as unsandboxed. To get to option (b), pylon keeps its existing SDK-function → host-RPC → approval path and adds an OS sandbox around the kernel process. Raw Python then cannot touch anything outside the sandbox, and anything privileged must go through the gated SDK.
- The `caller`/pause design shows that in-code tool calls can use the same approval UI as direct calls. The only thing missing in pylon is that raw syscalls aren't forced through that path.

### Gaps
- The MCP post doesn't describe how tool calls made from inside code are authorized beyond data-flow rules.
- Anthropic doesn't publicly document the internal isolation technology of its code-execution containers (gVisor, VM, etc.). I found no primary source.

---

## 2. How comparable code-as-action systems handle permissions

### Takeaway
Almost every production code-as-action system isolates execution at the OS or VM level: OpenHands uses Docker, Manus uses Firecracker microVMs via E2B, Anthropic and OpenAI use hosted containers, and smolagents recommends remote executors. Systems that run locally rely on an approval gate plus an OS sandbox. smolagents' in-process restricted interpreter is the cautionary example. It is explicitly "not a security sandbox" and has had at least two CVE sandbox escapes.

### Cited Findings
**CodeAct (Wang et al.)**
- CodeAct uses executable Python as a unified action space, with a Python interpreter running across multiple turns. It reports "up to 20% higher success rate" across 17 LLMs. Authors: Xingyao Wang, Yangyi Chen, Lifan Yuan, Yizhe Zhang, Yunzhu Li, Hao Peng, Heng Ji. ICML 2024; v1 posted 1 Feb 2024. The abstract does not discuss sandboxing. — [arXiv 2402.01030](https://arxiv.org/abs/2402.01030)

**smolagents (Hugging Face)**
- **How `LocalPythonExecutor` works:** it parses the AST and executes it op by op. Imports are disallowed unless authorized, and submodule access is disabled unless allowed (e.g. `numpy.*`). The elementary-operation count is capped (e.g. "Maximum number of 1000000 iterations in While loop exceeded"). Any undefined operation raises an error. The docs warn that "seemingly innocuous packages like `random` can give access to potentially harmful submodules, as in `random._os`." — [smolagents secure code execution](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution)
- **Official warnings:** "no local python sandbox can ever be completely secure … The only way to run LLM-generated code with truly robust security isolation is to use remote execution options like E2B or Docker". The docs also note that an allowed package like Pillow could fill the disk. — [smolagents secure code execution](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution)
- **API reference (v1.26.0):** `LocalPythonExecutor` "is not a security sandbox: for isolated execution of untrusted code, use a remote executor." Remote executors documented: `BlaxelExecutor`, `E2BExecutor`, `ModalExecutor`, `DockerExecutor` (Jupyter Kernel Gateway in Docker). Remote executors serialize state as JSON by default, and `allow_pickle=True` comes with a warning that "Pickle deserialization can execute arbitrary code". — [smolagents python_executors reference](https://huggingface.co/docs/smolagents/en/reference/python_executors)
- **Two documented patterns:** (1) only code snippets run in the sandbox while agent and model stay local; (2) the whole agent runs in the sandbox, which may require passing API keys inside. — [smolagents secure code execution](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution)
- **CVE-2025-5120:** sandbox escape → RCE in smolagents 1.14.0 `local_python_executor.py`, "inadequately restricts Python code execution despite employing static and dynamic checks". Fixed in 1.17.0. — [NVD CVE-2025-5120](https://nvd.nist.gov/vuln/detail/CVE-2025-5120)
- **CVE-2025-9959 (JFrog):** "Incomplete validation of dunder attributes" lets code walk `__class__` → `__bases__` → `__subclasses__()` to reach `subprocess.Popen` and run OS commands. Affects versions below 1.21.0, CVSS 7.6, and requires prompt injection. JFrog recommends avoiding the local executor and using `executor_type='wasm'`. — [JFrog advisory](https://research.jfrog.com/vulnerabilities/smolagents-local-python-sandbox-escape-jfsa-2025-001434277/), [NVD CVE-2025-9959](https://nvd.nist.gov/vuln/detail/CVE-2025-9959)
- **WasmExecutor status is unclear:** a Hugging Face community post says v1.20.0 added a Pyodide + Deno WasmExecutor ([HF post](https://huggingface.co/posts/albertvillanova/918618201277855)). The current v1.26.0 executor reference lists no WasmExecutor ([reference](https://huggingface.co/docs/smolagents/en/reference/python_executors)), and an aggregator reports it was removed ([releases.sh](https://releases.sh/hugging-face/smolagents)). These sources conflict.

**OpenHands**
- **Confirmation policies:** `AlwaysConfirm()`, `NeverConfirm()`, `ConfirmRisky()`. The agent pauses in `WAITING_FOR_CONFIRMATION` until the user approves or rejects, and a rejection can carry feedback. — [OpenHands SDK security guide](https://docs.openhands.dev/sdk/guides/security)
- **Security analyzer:** `LLMSecurityAnalyzer` has the model annotate each action with a risk level (LOW/MEDIUM/HIGH/UNKNOWN). HIGH "requires confirmation". Caveats: "Setting an analyzer does not automatically change confirmation behavior" and "conversation.execute_tool() bypasses the analyzer and confirmation policy". The guide recommends pairing this with Docker isolation. — [OpenHands SDK security guide](https://docs.openhands.dev/sdk/guides/security)
- **Docker sandbox:** this is the default and recommended local mode, and "runs the agent server inside a Docker container". The workspace is mounted in, and "Anything mounted read-write into /workspace can be modified by the agent." — [OpenHands Docker sandbox docs](https://docs.openhands.dev/openhands/usage/runtimes/docker)

**Open Interpreter**
- The current docs (site rewritten) say: "A sandbox decides what is even possible, and an approval mode decides when to ask first", and the agent "asks before it escalates beyond the current sandbox". — [Open Interpreter docs](https://www.openinterpreter.com/docs/terminal)
- The legacy `safe_mode` page (off/ask/auto with semgrep) now redirects, and the GitHub source path returned 404, so I could not verify its current status. — [old URL redirects](https://docs.openinterpreter.com/safety/safe-mode)

**Manus**
- Manus gives each task "a fully isolated cloud virtual machine", which sleeps and is recycled after 7 days (Free) or 21 days (Pro). — [Manus blog](https://manus.im/blog/manus-sandbox)
- E2B's case study says Manus uses E2B Firecracker microVMs with roughly 150 ms startup, and also self-hosts E2B. This is vendor marketing, and Manus's own post does not name E2B. — [E2B case study](https://e2b.dev/blog/how-manus-uses-e2b-to-provide-agents-with-virtual-computers)

**Codex CLI and Claude Code** (shell-command agents, but the closest local analogues; details in section 4)
- Both constrain commands with OS sandboxes in the user's own environment rather than moving work into a VM. — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/), [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)

### Inferences
- There is a clear pattern. **Hosted** products (Anthropic code execution, Manus, likely ChatGPT Code Interpreter) isolate at the VM/container level and keep credentials outside. **Local** tools (Codex, Claude Code, Open Interpreter's new design) use an OS-native sandbox plus approval-based escalation.
- The OpenHands caveat that `execute_tool()` bypasses the policy is the same structural problem pylon has: any path that doesn't go through the gate is ungated. Only an OS boundary closes all paths at once.

### Gaps
- **ChatGPT Code Interpreter:** I fetched no primary source on its isolation technology or network policy. It is widely described as a no-internet sandbox, but I have no citation, so treat that as unverified.
- **Jupyter-AI / notebook agents:** I found no source on their permission model. My inference (not verified) is that they run in the user's own Jupyter kernel with no isolation.
- I could not confirm whether the smolagents WasmExecutor still exists in current releases.

---

## 3. Why in-language restrictions (restricted builtins, AST filtering, audit hooks) are weak compared with OS sandboxing

### Takeaway
Python's introspection (dunder traversal, `__subclasses__`, module attributes such as `random._os`, C extensions, ctypes) leaves a huge, open-ended escape surface. CPython's own docs say audit hooks are not a sandbox, and AST interpreters keep getting bypassed (smolagents CVEs). An OS sandbox restricts the *process*, so it holds no matter which Python path the code takes, including child processes and native extensions.

### Cited Findings
- **CPython docs (gh-87604, 2022):** audit hooks "are not suitable for implementing a 'sandbox'. In particular, malicious code can trivially disable or bypass hooks added using this function." — [python-checkins GH-99372](https://www.python.org/pipermail/python-checkins/2022-November/180057.html)
- **PEP 578 scope:** a sandbox built on audit hooks is explicitly out of scope, and audit events are described as "a whack a mole game". — [PEP 578](https://peps.python.org/pep-0578/); [python-dev thread](https://www.python.org/pipermail/python-dev/2019-March/156923.html)
- **bpo-43438:** hooks are per-interpreter, not global. `sys.addaudithook()` "is really only design for testing, debugging, and playing around with auditing". A reporter also describes finding and clearing the hook list from C, which breaks the PEP's "cannot be removed" promise. This was prompted by CTF reports. — [bugs.python.org msg388299](https://bugs.python.org/msg388299); [issue43438 archive](https://mail.python.org/pipermail/python-bugs-list/2021-March/470720.html)
- **Escapes in practice:** an AST-interpreted allowlist sandbox was escaped through dunder traversal to `subprocess.Popen` (CVE-2025-9959) and through another bypass in 1.14.0 (CVE-2025-5120). — [JFrog](https://research.jfrog.com/vulnerabilities/smolagents-local-python-sandbox-escape-jfsa-2025-001434277/); [NVD](https://nvd.nist.gov/vuln/detail/CVE-2025-5120)
- **Allowed libraries widen the surface:** "Other advanced escape techniques might exploit deeper vulnerabilities in authorized packages." — [smolagents docs](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution)
- **OS-level enforcement reaches child processes:** Claude Code's sandbox restrictions are OS-level and "apply to subprocesses and scripts spawned by a command". — [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing). Codex: "Child processes inherit these restrictions." — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)

### Inferences
- For pylon, a restricted interpreter would also break the core value of a real Python 3.12 async REPL: arbitrary libraries, `pip` packages, `dill` snapshots. An audit hook can still be useful for *telemetry* (e.g. logging `open` events to show the user), but it should not be presented as enforcement. That matches the project rule of being honest about real failure paths.

### Gaps
- I didn't verify whether the hook-list-clearing technique from bpo-43438 was ever patched.

---

## 4. Local OS sandboxing options and how Codex CLI and Claude Code's sandbox-runtime implement them

### Takeaway
For a local single-user agent on Linux plus macOS, the converged industry answer (Codex, Claude Code) is **bubblewrap (user + mount + net namespaces) + seccomp + no_new_privs on Linux** and **Seatbelt/`sandbox-exec` with a generated SBPL profile on macOS**. The policy is: read-mostly root, explicit writable roots, protected subpaths (`.git`, config) re-bound read-only, and network removed except through a host-side proxy. Anthropic's `@anthropic-ai/sandbox-runtime` (`srt`) is a reusable npm CLI and library that implements exactly this today. Codex's `codex-linux-sandbox` is a bundled Rust helper and is less clearly meant for third-party use. Containers and microVMs isolate more strongly but are heavier and break host-native workflows. Landlock is a viable unprivileged in-process option on Linux, but Codex demoted it to legacy.

### Cited Findings

**Anthropic sandbox-runtime (`srt`)**
- **What it is:** it "uses native OS sandboxing primitives (`sandbox-exec` on macOS, `bubblewrap` on Linux) and proxy-based network filtering". It is a beta research preview, and "APIs and configuration formats may evolve." — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Reusable:** install with `npm install -g @anthropic-ai/sandbox-runtime`, giving the CLI `srt "<cmd>"` / `srt --settings file.json <cmd>`. As a library, `SandboxManager.initialize(config)` and `SandboxManager.wrapWithSandbox(cmd)` return a wrapped command string to spawn. `initialize` accepts an optional ask-callback for undecided hosts. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Filesystem policy:**
  - Reads are allowed by default, `denyRead` regions can be carved out, and `allowRead` overrides `denyRead`.
  - Writes are "denied everywhere" by default, `allowWrite` lists roots (e.g. `.`, `/tmp`), and `denyWrite` overrides `allowWrite` (e.g. `.env`).
  - macOS accepts glob patterns in the generated Seatbelt profile.
  - On Linux, bwrap binds literal paths. Globs in `denyRead` expand only against files that exist at wrap time, and "A skipped pattern hides nothing".
  
  — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Linux seccomp layer:** blocks Unix sockets (no path filtering is possible, so `allowUnixSockets` is ignored on Linux). It also refuses user/mount namespace creation and mount syscalls because "Bind-mount write protection only holds in the namespace where it was created", which breaks Chromium, rootless podman and nested bwrap unless `allowNestedUserNamespaces`. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Platform caveats:**
  - Ubuntu 24.04+ restricts unprivileged user namespaces, which must be lifted with a sysctl or AppArmor profile.
  - Linux needs `bubblewrap` and `socat`.
  - Running as root needs `CAP_SETFCAP`.
  - Weaker modes exist: `enableWeakerNestedSandbox` (Docker), `enableWeakerNetworkIsolation` (trustd exfil vector on macOS), `allowAppleEvents`.
  
  — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Effect in Claude Code:** sandboxing "safely reduces permission prompts by 84%" in internal usage. Claude can read and write its working directory but cannot modify files outside it. Restrictions are enforced with Linux bubblewrap and macOS seatbelt. — [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)

**Codex CLI**
- **Design (Nov 18 2026):** "Codex uses each platform's sandboxing facilities to constrain commands running in the user's existing environment". One cross-platform API takes a command, a permission profile and an optional network proxy.
  - The built-in `:workspace` profile writes only to the workspace, keeps `.git` and `.codex` read-only, allows broad reads, and has no network by default.
  - macOS uses Seatbelt via `sandbox-exec` with deny-by-default SBPL. "Apple has deprecated these tools", but Codex plans to keep using them.
  - Linux uses bwrap plus seccomp-bpf and `no_new_privs`.
  - Windows is moving to Microsoft's MXC library.
  
  — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)
- **Lessons from that post:** broad reads leave sensitive files readable; a sandbox alone is not enough (a malicious change to a local package runs later, outside the sandbox); containers break host-native workflows such as iOS builds; wildcard domains and DNS can still exfiltrate; MCP servers are not sandboxed by default. — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)
- **Linux helper (`codex-rs/linux-sandbox`):**
  - Standalone `codex-linux-sandbox` executable. It uses the `bwrap` on PATH or falls back to a bundled one.
  - Root is mounted read-only, writable roots are bound writable on top, and protected paths (`.git`, resolved `gitdir:` targets, `.codex`) are re-bound read-only. Symlinks and missing protected components are masked with `/dev/null`. A fresh `/proc` is mounted.
  - Namespaces: `--unshare-user` always, `--unshare-pid` by default, `--unshare-net` when network is restricted.
  - After that it sets `PR_SET_NO_NEW_PRIVS` and seccomp. "All modes block `io_uring` to prevent bypassing socket-family restrictions."
  - Legacy Landlock "cannot isolate app-server Unix sockets" and is rejected for filesystem-restricted policies.
  - WSL1 is unsupported.
  
  — [codex linux-sandbox README](https://raw.githubusercontent.com/openai/codex/main/codex-rs/linux-sandbox/README.md)
- **Modes and policies:**
  - Sandbox modes: `read-only`, `workspace-write` (default), `danger-full-access`.
  - Approval policies: `on-request` ("works inside the sandbox by default and asks when it needs to go beyond that boundary"), `never`. `untrusted` is retired.
  - `sandbox_workspace_write.writable_roots` extends where it can write.
  - `approvals_reviewer = auto_review` sends eligible requests to a reviewer agent.
  - "The sandbox applies to spawned commands, not just to built-in file operations."
  
  — [Codex sandboxing docs](https://learn.chatgpt.com/docs/sandboxing.md)
- **Third-party reuse:** a crate called `zerobox-linux-sandbox` on docs.rs appears to mirror or derive from the Codex Linux sandbox, so the code is being reused (MIT/Apache-licensed Codex repo). — [docs.rs zerobox-linux-sandbox](https://docs.rs/crate/zerobox-linux-sandbox/0.3.3)

**Bubblewrap**
- "bubblewrap is not a complete, ready-made sandbox with a specific security policy". The caller defines the policy.
  - It creates an empty mount namespace on tmpfs and can unshare PID/IPC/UTS/net/user. In a new network namespace only loopback exists.
  - It accepts seccomp filters.
  - Setuid mode has been removed, so it relies on unprivileged user namespaces.
  - Without a TIOCSTI seccomp filter, `--new-session` is needed. Anything bind-mounted in (e.g. a D-Bus socket) can be used to escalate.
  - Firejail is contrasted as a larger setuid tool.
  
  — [bubblewrap README](https://github.com/containers/bubblewrap)

**Landlock (Linux LSM)**
- "Landlock empowers any process, including unprivileged ones, to securely restrict themselves". It arrived in Linux 5.13 and requires the LSM to be enabled.
  - ABI history: v2 REFER, v3 TRUNCATE, v4 TCP bind/connect by port, v5 device IOCTL, v6 scoping of abstract Unix sockets and signals, v7 logging, v8 TSYNC (all threads), v9 pathname Unix socket resolve, v10 UDP, v11 NO_NEW_PRIVS flag, v12 capability/namespace restrictions.
  - Policies are inherited by children and can only be tightened ("there is no way to remove its security policy"), with a maximum of 16 layers.
  - It cannot restrict `chdir`, `stat`, `chmod`, `chown`, `utime`, `access`, etc.
  - The docs recommend best-effort ABI detection.
  
  — [Linux kernel Landlock docs](https://docs.kernel.org/userspace-api/landlock.html)

**VMs and userspace kernels**
- **Firecracker:** separate guest kernel under KVM, boot "under 125 ms", under 5 MiB overhead, needs `/dev/kvm`.
- **gVisor:** userspace Go kernel intercepting syscalls, runs on any Linux host, "implements only a subset of the Linux syscall ABI" (e.g. io_uring disabled by default).
- The article prefers Firecracker for install/git/test agent loops. It does not address macOS.

— [Fly.io: Firecracker vs gVisor](https://fly.io/learn/firecracker-vs-gvisor/)

**Containers**
- smolagents' Docker hardening example: `mem_limit`, `cpu_quota`, `pids_limit`, `no-new-privileges`, `cap_drop=["ALL"]`, `USER nobody`. — [smolagents docs](https://huggingface.co/docs/smolagents/tutorials/secure_code_execution)
- The Codex team notes containers break host-native workflows. — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)

### Inferences
- **Lowest-effort fit for pylon:** launch the persistent `python3 -m ptc_worker` kernel *under* `srt`, or under a direct bwrap/sandbox-exec invocation built by the Zig daemon. Write roots would be the workspace plus `~/.pylon` scratch/snapshot dirs; `.git` (and pylon's shadow git dir, if inside the workspace) read-only; no network. The daemon-to-kernel channel must be an inherited fd (stdin/stdout pipes or a pre-opened socketpair), not a new Unix-socket connect, because both srt and Codex block new Unix sockets via seccomp. Socketpairs and inherited fds stay usable (Codex README: "Socketpairs remain allowed").
- **Persistent-process implication:** the sandbox policy is fixed at kernel spawn. Widening it for one approved action would need either a kernel restart (losing REPL state, though pylon's dill snapshots could restore it) or routing the privileged action to the host through the SDK (see section 5). The second approach preserves state and reuses pylon's existing approval gate.
- **Making `sh.run` consistent:** `sh.run` executed by the daemon could itself be wrapped with the same sandbox profile (as Codex and Claude Code do for shell commands), so "approval" is only needed for out-of-sandbox escalation. That is the main source of the 84% prompt reduction Anthropic reports.
- **Why not Landlock alone:** Landlock could be applied by the kernel to itself at startup without external binaries (Python via ctypes or a small helper). But it gives no network-namespace or proxy story on older ABIs and has no macOS equivalent. Codex abandoned it as primary.
- **Dependency choice for a Zig/Bun/Python stack:** `srt` is a Node/npm dependency (Bun can likely run it, but that is unverified). Alternatively, pylon can generate bwrap argv and SBPL profiles itself, following Codex's documented layout. Under the "do not over-defend" rule, a single well-tested profile (workspace writable, `.git` read-only, network off) is probably the right first step.

### Gaps
- I couldn't fetch the Codex Seatbelt base profile (`seatbelt_base_policy.sbpl`) or Claude Code's exact SBPL to quote. The Codex README covers Linux only.
- Mapping Landlock ABI versions to kernel versions: from memory (unverified), ABI 4 ≈ 6.7, ABI 5 ≈ 6.10, ABI 6 ≈ 6.12. ABI 10–12 appear in the current kernel docs, but I didn't confirm which kernel release first shipped them.
- I found no authoritative Apple statement on `sandbox-exec` removal timelines. Only Codex's note that it is deprecated but still used.
- Firejail and nsjail: I fetched no primary sources beyond bubblewrap's comparison note.
- Whether `srt` runs under Bun without Node is untested.
- I didn't fetch a Pyodide/WASM-specific source. Practical note (inference): WASM Python cannot run arbitrary native wheels or `subprocess`, which conflicts with pylon's `sh.run` and its general-purpose REPL goals.

---

## 5. Escalation from inside a sandboxed process

### Takeaway
Two patterns dominate. (a) **Re-run outside, or with wider permissions, after approval:** Codex's `require_escalated` / `with_additional_permissions` per command, and Claude Code's "user is notified and decides". This works for one-shot commands. (b) **Broker or proxy on the host:** the sandbox has no ambient authority and asks a host-side process (network proxy, git proxy, tool RPC) to do privileged things, and the host enforces policy and approvals. For a persistent kernel, (b) is the natural fit: it is exactly Anthropic PTC's "protocol for running tool calls outside the sandbox".

### Cited Findings
- **Codex:** each `exec_command` has a `sandbox_permissions` field.
  - `use_default` runs under the turn's default profile.
  - `with_additional_permissions` requests expanded access within the sandbox.
  - `require_escalated` asks to run outside the sandbox, with a user-facing justification.
  
  The harness grants based on user preferences, by prompting the user or by auto-review. "Only approved commands run with the relevant profile and proxy." — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)
- **Codex approvals:** with `on-request`, the agent "asks when it needs to go beyond that boundary". When several scopes are offered, "choose the narrowest scope that lets the task continue". Automatic review "doesn't change the sandbox boundary". — [Codex sandboxing docs](https://learn.chatgpt.com/docs/sandboxing.md)
- **Claude Code:** if a sandboxed command tries to reach something outside the boundaries, the user is notified and can allow it. Boundaries are configurable by path and domain. — [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- **Claude Code on the web (broker pattern):** "sensitive credentials (such as git credentials or signing keys) are never inside the sandbox". The sandbox authenticates to a git proxy with a scoped credential. The proxy checks the request (e.g. push only to the configured branch) and then attaches the real token. — [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- **Anthropic PTC:** in-code tool calls pause and surface to the client as `tool_use`. Self-managed variants "need a protocol for running tool calls outside the sandbox". — [Anthropic PTC docs](https://platform.claude.com/docs/en/agents-and-tools/tool-use/programmatic-tool-calling)
- **srt network ask-callback:** `SandboxManager.initialize()` takes an ask callback for hosts that aren't decided yet (never invoked under `strictAllowlist`), so the proxy is effectively the escalation point for network access. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Per-command allow IDs in srt** "must be unguessable: at least 128 bits of randomness", because a sandboxed process presenting another invocation's ID gets that invocation's allows. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)

### Inferences
- **Pylon mapping:** the kernel runs sandboxed (workspace writable, no network). `fs.write` outside the workspace, `sh.run` needing network, and similar actions become SDK calls that RPC to the daemon. The daemon applies the existing approval gate and performs the action outside the sandbox (or runs `sh.run` under a wider profile). Raw `open('/etc/x','w')` from Python fails with `PermissionError` (EACCES/EROFS), which is an honest, visible failure the model can react to by calling the SDK instead. This matches the project rule of reporting real state rather than faking success.
- **Approval-ID hygiene:** if approvals are tied to request IDs over the RPC channel, the srt guidance (unguessable IDs) applies, because sandboxed code shares that channel.
- **Restarts are costly:** restarting a persistent kernel to widen its sandbox throws away REPL state. Brokering via RPC avoids that and is the standard design.

### Gaps
- None of the sources describe a *persistent REPL* (rather than per-command) that changes its sandbox mid-session. I found no precedent for in-place widening. srt's `--control-fd` live-config feature is mentioned in its README, but I did not verify whether it can widen filesystem rules of an already-running process (bind mounts are fixed at spawn, so likely only network/proxy rules).

---

## 6. Network isolation: namespace plus proxy with a domain allowlist

### Takeaway
Both Anthropic and OpenAI use the same design. Remove direct network from the sandbox (Linux: `--unshare-net` empty namespace; macOS: Seatbelt allows only a localhost proxy port). Expose a host-side HTTP + SOCKS5 proxy that enforces a domain allow/deny list and can hold unknown domains for approval. Programs that ignore proxy env vars simply get no network.

### Cited Findings
- **srt on Linux:** "The network namespace of the sandboxed process is removed entirely, so all network traffic must go through the proxies running on the host (listening on Unix sockets that are bind-mounted into the sandbox)". `socat` relays the traffic. There is an HTTP proxy plus a SOCKS5 proxy for other TCP. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **srt on macOS:** "The Seatbelt profile allows communication only to a specific localhost port. The proxies listen on this port". — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **srt policy:** denied by default, with `allowedDomains` / `deniedDomains` supporting `*` wildcards and `:port`. Resolved addresses are checked against loopback, link-local and cloud-metadata ranges to block DNS-rebinding against allowlisted names. — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime)
- **Both halves are needed:** "Without file isolation, a compromised process could exfiltrate SSH keys… Without network isolation, a process could escape the sandbox". — [sandbox-runtime README](https://github.com/anthropic-experimental/sandbox-runtime); "effective sandboxing requires _both_ filesystem and network isolation" — [Anthropic: Claude Code sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- **Codex proxy:** a shared HTTP + SOCKS5 proxy, advertised via `HTTP_PROXY` etc. Deny rules beat allow rules, and unmatched requests can be held for approval. "even a DNS lookup can leak information encoded in a hostname." OS rules block direct connections, so programs ignoring proxy vars can't reach the network. — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)
- **Codex Linux managed-proxy mode:** `--unshare-net` plus an internal TCP→UDS→TCP bridge. After the bridge is up, seccomp blocks new standalone Unix sockets (socketpairs still allowed). — [codex linux-sandbox README](https://raw.githubusercontent.com/openai/codex/main/codex-rs/linux-sandbox/README.md)
- **Remaining exfiltration risk:** wildcard domain rules and DNS can still exfiltrate. — [OpenAI: Inside the Codex sandbox](https://openai.com/index/inside-the-codex-sandbox/)
- **Landlock alternative:** ABI v4+ can restrict TCP bind/connect by *port* and v10 adds UDP, but it has no domain-level filtering. — [Landlock docs](https://docs.kernel.org/userspace-api/landlock.html)

### Inferences
- For pylon's first iteration, "no network in the kernel" (bwrap `--unshare-net` / Seatbelt deny network) is simple and honest. Network-needing work goes through `sh.run` or a future `net.fetch` SDK call that the daemon gates. A full allowlist proxy is only worth building (or borrowing via `srt`) once real tasks need it, such as `pip install` from inside the kernel. This follows the project's "do not over-defend" rule.

### Gaps
- I did not find documentation on how either proxy handles non-proxy-aware protocols beyond "no network" (e.g. Codex's experimental transparent TCP mode has noted limits: no general UDP/QUIC/ICMP). — [codex linux-sandbox README](https://raw.githubusercontent.com/openai/codex/main/codex-rs/linux-sandbox/README.md)
