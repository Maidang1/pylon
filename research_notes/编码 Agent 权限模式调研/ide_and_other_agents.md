# Permission / Approval / Sandbox Models of IDE-based and Other Coding Agents (state as of Dec 2026)

Scope: Cursor (now under SpaceXAI / "Grok Build" docs), Cline, Roo Code, OpenCode, GitHub Copilot (CLI, VS Code, cloud agent), Amp, Aider, plus brief notes on Windsurf/Devin Desktop, Zed, Kiro, cloud agents (Codex cloud, Jules, Copilot cloud agent), OpenHands. Excludes Claude Code, Codex CLI, Gemini CLI except where they appear inside another product. All docs were fetched on 2026-12-01 unless noted.

## Q1. Cursor: what run modes, sandbox and protections exist, and what happened to the denylist?

### Takeaway
Cursor moved from "ask / allowlist+denylist / YOLO" (2025) to a sandbox-centric model: three run modes (Auto-review [recommended default since 3.6], Allowlist, Run Everything), an OS-level sandbox (Seatbelt on macOS; Landlock+seccomp on Linux) with workspace-only writes and default-deny network, an LLM classifier for calls that can't be sandboxed, and separate "protections" (browser, file deletion, external files). The 2025 denylist was shown to be trivially bypassable and was deprecated; the 2026 sandbox in turn was escaped by writing files that trusted out-of-sandbox tools later execute.

### Cited Findings
**Product/ownership context (important for citations)**
- As of 2026-12-01, `cursor.com/docs/...` URLs return 308 redirects to `docs.grok.com/build/agents-window/...` (observed directly when fetching `https://cursor.com/docs/agent/terminal` and `https://cursor.com/docs/agent/security/run-modes.md`). The run-modes page names the product "Grok Build" but still uses `~/.cursor/` paths, mentions the "legacy Cursor CLI (`cursor-agent`)", and sets env var `CURSOR_AGENT` — [Grok Build docs: Run Modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md); [Terminal](https://docs.grok.com/build/agents-window/agent/tools/terminal)
- SpaceX's acquisition of Cursor reportedly completed Aug 14, 2026; Cursor said it is joining the SpaceXAI team to work on Grok Build, Grok Bot, the Grok API and Cursor — [9to5Mac](https://9to5mac.com/2026/04/22/spacex-lands-deal-to-likely-purchase-claude-code-and-openai-codex-competitor/); [explainx (secondary)](https://explainx.ai/blog/spacex-cursor-acquisition-closed-grok-branding-august-2026). Forum users report Grok Build and Cursor CLI are still distinct products — [Cursor forum](https://forum.cursor.com/t/will-cursor-discontinue-agent-cli-after-grok-build-acquisition/171257). (Source quality on corporate details is mixed; the redirect itself is first-hand.)

**Run modes (current)** — all from [Run Modes page](https://docs.grok.com/build/agents-window/agent/security/run-modes.md)
- Set in Settings > Agents > Approvals & Execution. Three modes:
  - **Auto-review**: allowlisted calls run immediately; other shell commands run in the sandbox when possible; calls that can't be sandboxed go to a classifier. Described as "the safest useful setup for most people", "shipped as the recommended default" in v3.6.
  - **Allowlist**: allowlisted actions run without approval; sandbox optional for shell; no classifier.
  - **Run Everything**: every tool call runs automatically; no sandbox, no classifier (successor of "YOLO").
- **"Ask Every Time" was deprecated in 3.5**; its equivalent is Allowlist with an empty allowlist.
- Run Modes apply to local agents only; Cloud Agents don't use them.
- **Classifier**: applies to shell, MCP and Fetch tool calls; models are Gemini 3.5 Flash Lite with Claude 4.5 Haiku fallback; the classifier itself can run read-only `ReadFile`/`Grep`/`Glob`/`ListDir` to gather context. Configured via `permissions.json` (`~/.cursor/` and `<project>/.cursor/`, merged) with plain-English `allow_instructions` / `block_instructions`; team dashboard config overrides both. When blocked, the agent may try another approach or surface an approval prompt. Explicit warning: "Auto-review is not a security boundary"; "The classifier can make mistakes."
- **Sandbox filesystem**: writes allowed inside workspace; protected paths include `.git/config`, `.git/hooks`, `.vscode`, `.cursorignore` and sensitive config files. Read access setting: **System** (default; outside reads allowed) or **Workspace** (outside reads need approval unless on a **Read Allowlist**; requires v3.23+). Temp: `/tmp` writable under System; private per-project `$TMPDIR` under Workspace; `disableTmpWrite`, Linux `privateTmp`.
- **Sandbox network**: modes "sandbox.json Only", "sandbox.json + Defaults" (default; adds npm, PyPI, crates.io, GitHub etc.), "Allow All". Network blocked by default until opened.
- **OS mechanisms**: macOS Seatbelt via `sandbox-exec` with a generated profile covering the whole subprocess tree; Linux Landlock (fs) + seccomp (syscalls), requires kernel ≥6.2 / Landlock v3 + unprivileged user namespaces — **if unmet, falls back to asking for approval before commands run**. Linux sandbox remaps process to UID 0 in the namespace (`$CURSOR_ORIG_UID` for host identity).
- `sandbox.json` at `~/.cursor/sandbox.json` and `<project>/.cursor/sandbox.json` (project wins) controls network policy, extra readable/writable paths, temp writes, shared build caches; "Team policies and hardcoded security rules layer on top, so local files cannot weaken them."
- **Escape / rerun**: commands needing full network, out-of-workspace writes or privileged ops can't be sandboxed and go to the classifier; if a sandboxed command fails on a sandbox restriction, the agent can rerun it outside the sandbox (reviewed by classifier); the UI indicates when a command runs outside the sandbox and asks for approval.
- **Protections** (can require approval even in automatic modes): Browser Protection, File-Deletion Protection (incl. `rm`), External-File Protection (create/modify/delete outside workspace). No separate MCP or dotfile protection is described on the current page (dotfiles appear only as sandbox-protected paths).
- Team admins can restrict available modes, sandbox network rules, and team read policy; team settings override individual/project settings.

**Known gaps / user reports in 2026**
- Forum thread argues the workspace read limit doesn't cover Run Everything, allowlisted commands run outside the sandbox, and in Auto-review the agent can request an unsandboxed command which, if the classifier approves, runs fully unsandboxed — [Cursor forum "Workspace restriction still has obvious holes"](https://forum.cursor.com/t/workspace-restriction-still-has-obvious-holes/177516)
- Bug reports: command allowlist "silently ignored" when "Auto-Run in Sandbox" is enabled; sandbox variant auto-runs supported commands even with an empty allowlist — [forum 152136](https://forum.cursor.com/t/command-allowlist-is-silently-ignored-when-auto-run-in-sandbox-is-enabled/152136); [forum: Allow list disappears unless you choose sandbox](https://forum.cursor.com/t/allow-list-disappears-unless-you-choose-sandbox/158102). (Unverified by Cursor.)

**Incidents / security research**
- **Backslash Security, "The Denylist Delusion" (July 21, 2025)**: found ≥4 ways to bypass Cursor's YOLO-mode denylist — obfuscation (e.g. base64), subshells (`$(...)`/backticks not parsed), writing and running shell scripts, quoting tricks. Quote: "for every command in a Cursor denylist, there are infinite commands not present in the denylist which… have the same behavior." Backslash also said file-deletion protection is undermined by arbitrary command execution, and that Cursor intended to deprecate the denylist in v1.3 — [Backslash blog](https://www.backslash.security/blog/cursor-ai-security-flaw-autorun-denylist); [The Register](https://www.theregister.com/2025/07/21/cursor_ai_safeguards_easily_bypassed/)
- Earlier user reports: YOLO mode bypassing allowlist via `&&` chaining and not respecting the denied command list — [forum 36505](https://forum.cursor.com/t/yolo-mode-bypasses-command-allowlist-using/36505); [forum 58216](https://forum.cursor.com/t/cursor-yolo-mode-not-respect-denied-command-list/58216)
- **Pillar Security "Week of Sandbox Escapes" (reported July 20, 2026)**: technique = agent stays inside sandbox but writes workspace files that trusted out-of-sandbox tools later execute. Cursor findings: (1) workspace-controlled `.claude` hook config → unsandboxed execution, CVE-2026-48124, fixed in 3.0.0; (2) agent edited a virtualenv interpreter that Cursor's Python extension ran during discovery; (3) git metadata outside `.git` folder enabled fsmonitor execution bypassing path-based rules (fixed 3.0.0); (4) privileged local Docker socket reachable from agents (also affected Codex, Gemini CLI; fixed). Lessons: filename/command denylists can't keep up with the OS; workspace config files are effectively code; allowlists trusting command names (not args) are unsafe — [BleepingComputer](https://www.bleepingcomputer.com/news/security/cursor-codex-gemini-cli-antigravity-hit-by-sandbox-escapes/); see also [CSA research note, July 2026](https://labs.cloudsecurityalliance.org/wp-content/uploads/2026/07/CSA_research_note_ai_coding_agent_sandbox_escapes_20260722-csa-styled.pdf) (not read in full)

**Grok Build CLI (successor/sibling of Cursor CLI)**
- Modes: **Ask** (default, "Prompt for anything not already allowed"), **Auto** (classifier auto-approves safe tools; dangerous ones may still prompt), **Always-approve** (deny rules and PreToolUse hooks still apply). Shift+Tab cycles Normal → Plan → Auto → Always-approve. Rules in `[permission]` table: `{ action = "allow", tool = "bash", pattern = "git *" }`; tools Bash/Edit/Read/Grep/MCPTool/WebFetch/WebSearch; `deny` always wins; no separate ask list. Default mode settable only in user config (`~/.grok/config.toml`), not project config. Remembered "always allow" grants still prompt for dangerous patterns like `rm` and `git push` unless explicitly allowed in config/CLI. Plan review is not skipped under Auto/Always-approve. Sandbox is separate from approval — [Grok Build Permissions](https://docs.grok.com/build/features/permissions.md)
- Grok Build sandbox modes: off (default), workspace, devbox; profiles in `sandbox.toml`; Landlock/Seatbelt — [x.ai Grok Build sandbox (search snippet)](https://docs.x.ai/build/features/sandbox); [grok-build user guide](https://raw.githubusercontent.com/xai-org/grok-build/main/crates/codegen/xai-grok-pager/docs/user-guide/18-sandbox.md) (snippet only; not fetched in full)

### Inferences
- Cursor's arc (denylist → bypassed → deprecated → OS sandbox + classifier + "not a security boundary" disclaimers) is the clearest public case study that string-matching command lists are not a security control; the sandbox carries the actual guarantee and approvals become a UX/intent layer.
- The "if Landlock unavailable, fall back to asking" behavior is a notable honest-failure design: lack of a sandbox degrades to more prompts, not silent unsandboxed execution.
- Pillar's findings imply that protected-path lists inside the sandbox (`.git/hooks`, `.vscode`, etc.) need to cover every file any trusted host tool will auto-execute — an open-ended list.

### Gaps
- Exact date Cursor 2.x first shipped the sandboxed terminal and the original "ask to run outside sandbox" UX wording could not be fetched (cursor.com changelog/docs now redirect to docs.grok.com). Treat the 3.x docs as current behavior.
- The factory default run mode for new installs is not stated explicitly (only "recommended default" since 3.6).
- Former MCP-specific and dotfile-specific protections from 1.x/2.x docs could not be confirmed as still existing.

## Q2. Cline and Roo Code: per-category auto-approve, YOLO, Plan/Act

### Takeaway
Cline uses coarse per-category toggles (read/edit × inside/outside workspace, safe vs all commands, browser, MCP) where "safe" is decided by the model via a `requires_approval` flag, plus a one-click YOLO mode and a read-only Plan mode. Roo Code (a Cline fork) added deterministic prefix allow/deny lists, protected files and more categories — but Roo Code shut down on May 15, 2026 and its repo is archived.

### Cited Findings
**Cline (extension)** — [Cline Auto-Approve docs](https://docs.cline.bot/features/auto-approve)
- Categories: Read project files; Read all files (outside workspace; requires base Read); Edit project files; Edit all files (requires base Edit); Execute safe commands; Execute all commands (requires base Execute); Use the browser; Use MCP servers; Enable notifications.
- "Safe" determination: "There is no fixed allowlist." The model sets a `requires_approval` flag per command based on command + args; examples are "not guarantees". Commonly safe: `npm run build`, `npm test`, `git status`, `ls -la`, `cat package.json`; commonly requires approval: `npm install <pkg>`, `rm -rf`, `mv`, `sed -i`.
- Notifications: OS notifications when approval is required and when an auto-approved command has run 30 s.
- Recommendation: enable only "Read project files" and leave others off; if enabling edits, use Checkpoints for rollback.
- **YOLO mode**: auto-approves everything — file changes, terminal commands, browser, MCP, and Plan→Act transitions; "disables all safety checks"; enabled via Settings → Features → "YOLO Mode" with **no confirmation dialog**; suggested for prototyping/demos in isolated environments.
- **Cline CLI**: `CLINE_COMMAND_PERMISSIONS` env var takes JSON `{allow:[globs], deny:[globs], allowRedirects:bool}`; deny beats allow; e.g. allow `["npm *","git *"]`, deny `["rm -rf *","sudo *"]`; `allowRedirects` default false — [Cline CLI configuration](https://docs.cline.bot/cline-cli/configuration.md). A third-party mirror says each chained segment and subshell content is validated recursively (unconfirmed on official page).
- **Plan/Act**: Plan mode "cannot modify any files or execute commands" (read and search only); Act mode can edit and run; switching is manual; optional different models for Plan vs Act; rationale: keep planning focused and build context; recommends enabling Checkpoints before Act — [Cline Plan & Act](https://docs.cline.bot/core-workflows/plan-and-act)

**Roo Code** — [Roo Code auto-approve docs (archived)](https://roocodeinc.github.io/Roo-Code/features/auto-approving-actions)
- Master "Enabled" toggle + per-permission chips; keyboard shortcut toggles auto-approve while preserving selections.
- Categories with risk labels: Read (Medium; outside-workspace flag off by default); Write (High; outside-workspace flag; "Include protected files" to bypass default block on `.roo/` and `.rooignore`; write delay default 1000 ms so diagnostics can surface); Execute (High; **prefix allowlist and denylist; longest matching prefix wins; deny wins when equally or more specific**; `*` allowed in either list; allowed prefixes still don't auto-approve commands with dangerous parameter/process substitutions; docs suggest denying `rm`, `sudo`, `git push`, `npm publish`, and using deny-all `*` + specific allows for production); Browser (Medium); MCP (Medium-High; requires both global "Always approve MCP tools" and per-tool "Always allow" checkbox; per-tool permissions persist); Switch modes (Low); Subtasks (Low); Follow-up questions (Low; auto-selects first suggested answer after timeout 1–300 s, default 60 s).
- **Status**: Roo Code extension, Cloud and Router shut down May 15, 2026; repo archived; team moved to Roomote cloud agent; README points users to Cline and the community fork Zoo Code — [Roo Code blog: Sunsetting](https://roocode.com/blog/sunsetting-roo-code-extension-cloud-and-router); [Morph summary (secondary)](https://www.morphllm.com/roo-code)

### Inferences
- Cline's model-judged "safe command" flag is the weakest deterministic guarantee among the agents surveyed (a prompt-injected model can label anything safe); Roo's prefix lists with longest-match and substitution guard were an attempt to make this deterministic.
- Splitting each category into "inside workspace" vs "outside workspace" is a cheap, understandable boundary that several later designs (Cursor External-File Protection, OpenCode `external_directory`, Kiro) also adopt.

### Gaps
- Could not confirm whether Cline still has the "max auto-approved requests" counter in late 2026 (not mentioned on current auto-approve page).
- Roo Code's legacy "max requests/max cost" and `.rooprotected` details not found on the archived page.

## Q3. OpenCode: allow/ask/deny rule model, per-agent permissions, build vs plan

### Takeaway
OpenCode has the most "policy-engine-like" open-source design: ordered rules `{action, resource, effect}` with last-match-wins, per-agent rule appending, and "always" approvals persisted as project-scoped allow rules. Its V2 (2026) defaults are permissive: everything allowed except `.env` reads (ask), and `external_directory` no longer prompts by default — a change from V1.

### Cited Findings
- **V2 is current**: renames `permission`→`permissions`, `bash`→`shell`, `task`→`subagent`; config is an ordered array of rules; "`doom_loop` and `lsp` are not current V2 Core permission actions" — [OpenCode Permissions (V2)](https://opencode.ai/docs/permissions)
- Actions: `read`, `edit` (covers edit/write/patch), `glob`, `grep`, `shell`, `subagent`, `skill`, `question`, `webfetch`, `websearch`, `generate_image`, `external_directory`, `execute`, MCP `<server>_<tool>` and MCP resource actions; plugins can add actions — [same](https://opencode.ai/docs/permissions)
- Rules have `action`, `resource`, `effect` ∈ {allow, deny, ask}; unmatched → `ask`. Pattern: `*` (incl. `/`), `?`; whole-value match; shell pattern ending " *" also matches bare command (`git status *` matches `git status`). **Last matching rule wins**; load order: lower-priority config → global → agent rules. Multi-resource ops: any deny → deny; else any ask → ask. "Policies" run after rules and can only turn allow/ask into deny; global and Console-managed policies override project config (org can block a command a repo allows) — [same](https://opencode.ai/docs/permissions)
- **Defaults**: base policy allows `*`, asks for `*.env` and `*.env.*` reads, allows `*.env.example`; no default ask for `external_directory`, so outside-project access proceeds without prompt; an external path requires a separate `external_directory` decision before the tool's own decision — [same](https://opencode.ai/docs/permissions)
- **V1 (older) differences**: per-tool keys (`edit`, `bash` pattern map, `webfetch`, `doom_loop`, `external_directory`) with `doom_loop` and `external_directory` defaulting to `ask` — [search summary of older docs vs V2](https://opencode.ai/docs/permissions/) (V1 page not fetched directly; mark as outdated)
- **Approvals**: `once` (just this request); `always` (approve and save the tool's proposed patterns as **project-scoped allow rules**; never override configured deny; shell proposes command prefixes, webfetch proposes site, skills/subagents propose IDs); `reject` (rejects this and **every other pending permission request in the session**) — [same](https://opencode.ai/docs/permissions)
- **Shipped agents**: build (allows questions); plan (allows questions, **denies edits except under `~/.opencode/plan`**); general (denies questions and subagents); explore (denies everything except shell, read, glob, grep, webfetch, websearch, external dirs; asks for .env); title/summary (deny all). Agent rules under `agents.<id>.permissions` are appended after global rules; custom subagents use their own permissions, not a subset of the parent's — [same](https://opencode.ai/docs/permissions)
- **Rationale stated**: shell runs with the host user's full authority; directory inference from command text is best-effort so a narrow shell allowlist is preferred; commands the scanner can't analyze (malformed, `eval`) fail rather than auto-approve when a shell deny rule applies — [same](https://opencode.ai/docs/permissions)

### Inferences
- OpenCode explicitly does not sandbox; its permission model is a usability layer and its docs say so, steering safety to narrow allowlists.
- Note the subagent rule (subagent permissions are not a subset of parent's) — a design choice that differs from capability-attenuation approaches.

### Gaps
- No dated changelog entry found explaining the V1→V2 permission migration or why `external_directory` default changed to allow.

## Q4. GitHub Copilot: CLI flags, VS Code approval scopes, cloud agent firewall

### Takeaway
Copilot spans three models: (a) CLI with folder trust, `--allow-tool/--deny-tool` patterns (deny wins, even over `--yolo`), saved approvals scoped per repo root, an LLM "assisted" approval mode and optional local sandbox; (b) VS Code with permission levels (Manual/Assisted/Allow all), Once/Session/Always scopes, terminal auto-approve rules parsed per sub-command, and a terminal sandbox where "approval ≠ more access"; (c) the cloud agent, which relies on platform controls (ephemeral Actions runner, firewall, `copilot/` branch-only pushes, workflow approval, human merge).

### Cited Findings
**Copilot CLI**
- Folder trust prompt on startup: "Yes" (this session), "Yes, and remember this folder", "No". `/add-dir` grants access to more directories; asks to approve directories outside current location — [Use Copilot CLI](https://docs.github.com/en/copilot/how-tos/use-copilot-agents/use-copilot-cli)
- Tool approval prompt: "Yes" (once) / "Allow the tool for this location or session" (either "don't ask again" for this location incl. future sessions, or rest of running session) / "No, and tell Copilot what to do differently". Docs warn saving approval for broad commands like `rm` lets Copilot delete files without asking — [same](https://docs.github.com/en/copilot/how-tos/use-copilot-agents/use-copilot-cli)
- Flags: `--allow-tool`, `--deny-tool`, `--allow-all-tools`, `--allow-all`/`--yolo` (= all tools + all paths + all URLs), `--allow-url`/`--deny-url`, `--available-tools`/`--excluded-tools` (hide tools from model), `--assisted-approval` (non-interactive). Pattern syntax: `shell`, `shell(git commit)`, `shell(git:*)`, `read`, `write`, `write(.github/copilot-instructions.md)`, `MyMCP(create_issue)` — [Allowing tools](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools)
- **Deny wins over allow, including under `--allow-all` and saved approvals** — [same](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools)
- Saved approvals (shell, writes, MCP, memory, directories) in `~/.copilot/permissions-config.json`, **scoped to git repo root** (or cwd); URL approvals add the domain to `allowedUrls` in `~/.copilot/settings.json` and apply globally; CLI flags are not saved. `/reset-allowed-tools` revokes grants — [same](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools)
- Defaults: read-only ops generally auto-allowed; destructive shell, edits, URL access need permission. Warnings: "never set [allow-all] in an alias"; a shell command can do anything your user account can; enterprise admins can block allow-all — [same](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools)
- **Assisted permissions** (`/permissions assisted`, `defaultPermissionMode: "assisted"`): an LLM reviews eligible requests and approves those it judges safe; uncertain ones come to the user — [same](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools)
- **Sandbox**: local sandboxing (`/sandbox enable`) restricts commands/tools Copilot runs (fs, network, system); the CLI itself isn't sandboxed; `copilot --cloud` runs the whole session in a cloud sandbox; `copilot sandbox ca` manages the sandbox proxy CA; Shift+Tab cycles standard/plan/autopilot — [Use Copilot CLI](https://docs.github.com/en/copilot/how-tos/use-copilot-agents/use-copilot-cli); [CLI command reference](https://docs.github.com/en/copilot/reference/cli-command-reference)
- Repo-level settings `.github/copilot/settings.json` (+ `.local.json`); repos can only override allowed settings — [CLI command reference](https://docs.github.com/en/copilot/reference/cli-command-reference)

**VS Code agent (Copilot)** — [VS Code: Approvals and permissions](https://code.visualstudio.com/docs/agents/run/approvals)
- VS Code now hosts multiple "harnesses" each with its own vocabulary: Copilot (Manual [default] / Assisted / Allow all; Autopilot is a mode, not a permission level), Claude (Ask Before Edits [default] / Edit Automatically / Plan / Auto / Bypass Permissions), Codex (Default / Auto-Review / Full Access), deprecated Local harness (Default / Allow all / Autopilot; `chat.permissions.default`).
- Scopes: **Allow Once** (saves nothing); **In this Session** (persists on resume, not new sessions); **Always Allow** (future sessions on the same Agent Host). Local harness also offered session/workspace/user-profile. Terminal approvals cover exact command or suggested prefix; web fetch covers host; file approvals cover file or folder.
- `chat.tools.terminal.autoApprove`: map pattern → true/false; plain prefix or `/regex/`; **compound commands are matched per sub-command** (`npm run lint && npm run build` still prompts); `matchCommandLine` option; explicit ask beats allow; built-in default rules (viewable in default settings); matching is "best effort", use sandboxing.
- `chat.tools.global.autoApprove` skips all confirmations across workspaces (warning re prompt injection).
- URL approvals are two-phase: pre-fetch request approval (`chat.tools.urls.autoApprove`) and (local harness) post-fetch response approval before content enters context — "approving a request doesn't mean trusting the site's content".
- **Terminal sandbox**: toggled in permissions picker, can be org-required; limits files and network for the command and its children; **"Allow Outside Sandbox" is a separate approval**; design rationale: approving a command lets it run but does not expand its access.
- Enterprise: `chat.tools.eligibleForAutoApproval` marks tools ineligible for auto-approval (removes Allow all); orgs can set/restrict permission levels and harnesses.
- Tool approvals in the UI: "Allow Once" / "Skip"; installing a tool doesn't approve its actions — [VS Code agent tools](https://code.visualstudio.com/docs/copilot/agents/agent-tools)

**Copilot cloud (coding) agent**
- Firewall on by default; recommended allowlist (OS package repos, container registries, language registries, CAs, Playwright browser hosts) on by default; blocked requests surfaced as a warning in the PR body/comment; applies only to processes started by the agent's Bash tool (and built-in Playwright MCP in cloud sandboxes), **not** to other MCP servers or setup steps; "should not be treated as a comprehensive security solution"; org settings: Enabled/Disabled/Let repositories decide; domain or URL-prefix allow rules — [Customizing the firewall](https://docs.github.com/en/copilot/customizing-copilot/customizing-or-disabling-the-firewall-for-copilot-coding-agent)
- Built-in mitigations: only users with write access can trigger; pushes only to a new `copilot/` branch (or the PR branch); cannot run `git push` directly ("simple push operations" only); Actions workflows don't run until a write-access user clicks "Approve and run workflows"; requester cannot approve the PR; agent cannot mark ready/approve/merge; CodeQL + advisory DB + secret scanning before completing PR; hidden characters (e.g. HTML comments) filtered from input; co-authored, signed commits with session logs; untrusted-user events ignored for automations — [Risks and mitigations](https://docs.github.com/en/copilot/concepts/agents/cloud-agent/risks-and-mitigations)
- 59-minute max for Actions-based sessions; read-only without write access; rulesets can block Copilot — [About cloud agent](https://docs.github.com/en/copilot/concepts/agents/coding-agent/about-coding-agent)

### Inferences
- Copilot's cloud agent illustrates "permissionless inside, gated at the boundary": no per-tool prompts, but irreversible effects (merge, CI execution with secrets, network egress) are gated by platform mechanisms.
- Repo-root-scoped saved approvals + global URL approvals is a deliberate asymmetry (commands are project-specific; domains are not).

### Gaps
- Exact syntax for `--allow-url`/`--deny-url` and `--add-dir` CLI flag semantics weren't in the fetched excerpts; the full CLI reference (478 KB) was only partially read.
- OS mechanism of Copilot CLI / VS Code local sandbox not stated on fetched pages.

## Q5. Amp (Sourcegraph/Amp Inc.): from rule list to "no approvals by default" + plugins

### Takeaway
Amp has moved furthest toward "no prompts": current docs state "Amp does not ask for approval before running tools." Its earlier `amp.permissions` rule list (tool + matches → allow/reject/ask/delegate, first match wins, delegate to an external program or OPA) now survives only as a legacy built-in plugin; Amp recommends custom TypeScript plugins on a `tool.call` hook instead, citing "changes in how models work."

### Cited Findings
- "Amp does not ask for approval before running tools." Tool use is controlled via a custom plugin, which workspace admins can distribute as a global workspace plugin; warns that untrusted repos, MCP servers and external inputs can influence Amp, suggesting a policy plugin or isolated environment — [Amp legacy permissions rules / Permissions section](https://ampcode.com/docs/legacy-permissions-rules.txt); [manual appendix copy](https://ampcode.com/manual/appendix/legacy-permissions-rules.txt)
- Legacy docs: "we recommend moving to custom plugins for enforcing permissions due to the changes in how models work", linking to ampcode.com/news/neo; legacy syntax supported for backward compatibility; catch-all `ask '*'` or `reject '*'` for default-ask/deny — [search summary of legacy rules page](https://ampcode.com/docs/legacy-permissions-rules.txt) (the fetched page did not show all of these lines; partly from search snippet)
- "Neo" = rebuilt Amp CLI; it no longer asks permission unless the old system is configured, which now lives as a built-in plugin — [chatgate.ai (secondary)](https://chatgate.ai/post/neo-by-amp)
- **Rationale ("How We Think About Permissions")**: agents work best with feedback; blocking a tool makes the agent route around it (e.g., use Bash to read a file); undoable actions (git edits, amendable commits, DB backups) need fewer restrictions; better to build environments that recover from errors than prevent all; two operator types (risk-tolerant multi-agent users vs cautious reviewers) both valid. Mechanism (at time of writing): rules under `amp.permissions`, first match wins, allow/ask/reject with wildcard argument matching, plus **delegate** to a helper program receiving tool params as JSON and returning exit code 0=allow, 1=ask, 2=reject (stderr to model), optionally querying an Open Policy Agent server. Example patterns: ask before mass deletion; ask before reading home dotfiles; ask before `git push`; allow terraform but reject apply/destroy/force-unlock — [Amp: How We Think About Permissions](https://ampcode.com/notes/permissions)
- **Plugins**: `tool.call` hook runs before tool execution; results `allow`, `reject-and-continue`, `modify` (rewrite input), `synthesize` (return a fake result without running); asking is done via `ctx.ui.confirm(...)`; `requireHuman` flag ensures an approval dialog can't be answered by an agent; `onAnswered` records who approved; hook covers CLI/orb/runner tools incl. built-in and local MCP tools but **not** server-side tools like `Task`. Example plugin `no-destructive-git-operations.ts` allows known-safe git subcommands and asks an LLM (`amp.ai.ask`) whether others are destructive before confirming — [Amp Plugins](https://ampcode.com/docs/customize/plugins)
- `amp.mcpPermissions`: allow/reject rules matching MCP servers by `url` or `command`/`args`; first match; unmatched servers allowed; ignored in workspace settings (must be user/managed). `amp.dangerouslyAllowAll` is listed among settings Amp ignores in workspace settings. `amp.tools.disable` supports globs and `builtin:` prefix — [Amp CLI settings](https://ampcode.com/docs/cli/settings); [schema](https://ampcode.com/cli-settings.schema.json)
- Amp "Orbs": cloud machines created per thread — [Amp manual](https://ampcode.com/manual)

### Inferences
- Amp's evolution is a deliberate bet that frontier models + git undo + isolated cloud machines (orbs) make per-call approvals net-negative; policy becomes code (plugins) for those who need it.
- The `requireHuman` flag addresses a real multi-agent risk: subagents answering approval prompts on behalf of the user.
- Ignoring `dangerouslyAllowAll` and `mcpPermissions` in workspace (repo) settings prevents a cloned repo from escalating its own permissions — same idea as Kiro/Grok Build "default mode only from user config".

### Gaps
- Could not fetch the ampcode.com/news/neo post itself; the date of the default-no-approval change is unconfirmed.
- Whether `amp.dangerouslyAllowAll` still does anything now that approvals are off by default is unclear.

## Q6. Aider: `--yes-always` and git as the safety net

### Takeaway
Aider has essentially no permission system beyond confirmation prompts (which `--yes-always` answers yes to); its safety model is git: auto-commit every AI edit, pre-commit the user's dirty changes first, and provide `/undo`.

### Cited Findings
- `--yes-always`: "Always say yes to every confirmation"; `--auto-commits` default True; `--dirty-commits` default True; `--git` default True; `--suggest-shell-commands` default True; `--auto-lint` True; `--auto-test` False; `--read` for read-only files; `--subtree-only` — [Aider options](https://aider.chat/docs/config/options.html)
- Git safety net: offers to create a repo if none; commits each edit with a descriptive message; **commits pre-existing dirty changes before editing** so user work is separated from aider's; `/diff`, `/undo` ("Undo the last git commit if it was done by aider"), `/commit`, `/git`; "(aider)" attribution on author/committer; `--no-git` "not recommended — keep your own backups"; pre-commit hooks skipped by default (`--git-commit-verify` to run them) — [Aider git docs](https://aider.chat/docs/git.html); [Aider commands](https://aider.chat/docs/usage/commands.html)
- `/run` (alias `!`) runs shell commands user-initiated — [Aider commands](https://aider.chat/docs/usage/commands.html)

### Inferences
- Aider's model works because its tools are narrow (file edits + model-*suggested* shell commands); git undo covers edits but does not cover side effects of shell commands, network, or files outside the repo.

### Gaps
- The fetched pages do not explicitly document the confirmation prompt shown before running suggested shell commands or adding new files; behavior known from usage but not cited here.

## Q7. Briefly: Windsurf / Devin Desktop, Zed, Kiro

### Takeaway
Zed and Kiro have converged on rule engines similar to OpenCode/Claude Code (deny > ask/confirm > allow, regex/glob patterns, per-subcommand parsing, hardcoded non-overridable rules); Kiro is notable for workspace trust, admin "restrict-only" policies that fail closed, and an LLM "Approve for me" mode. Windsurf's docs now redirect to "Devin Desktop" with Code / Smart / Bypass Permissions modes.

### Cited Findings
**Windsurf → Devin Desktop**
- `docs.windsurf.com/windsurf/terminal` redirects (307) to `docs.devin.ai/desktop/terminal` (observed 2026-12-01). Session modes: **Code** (ask before uncovered commands), **Smart** (fast model auto-approves commands it judges safe), **Bypass Permissions** (runs uncovered commands unless org policy requires approval). Rules Allow/Ask/Deny with Devin CLI syntax `Exec(git status)`; "Deny rules have the highest priority". Teams/Enterprise admins can set rules for all members, enforce sandbox mode, limit selectable modes; org deny/ask override member rules and Bypass. Agent uses a dedicated terminal (zsh/bash) — [Devin Desktop terminal](https://docs.devin.ai/desktop/terminal)
- Older Windsurf levels (Disabled / Allowlist Only / Auto / Turbo) are not on the current page — treat as outdated (no current source found).

**Zed** — [Zed Tool Permissions](https://zed.dev/docs/ai/tool-permissions)
- `agent.tool_permissions.default`: `"confirm"` (default) / `"allow"` / `"deny"`; per-tool `default`, `always_allow`, `always_deny`, `always_confirm` with Rust-regex patterns (case-insensitive by default) matched against tool input (terminal command string — chained commands split and each checked; file paths for edit/write/delete/move/copy; URL for fetch; `mcp:<server>:<tool>` for MCP).
- Precedence: built-in security rules (non-overridable) > always_deny > always_confirm > always_allow > tool default > global default.
- Built-in rules only block recursive deletion of `/`, `~`, `$HOME`, `.`, `..` (incl. flag variants).
- **File edits inside the project don't prompt** even under "confirm" (review afterward), but `.zed/`, global config, `.agents/skills/` and symlinks escaping the project still prompt.
- Prompt options: Allow/Deny once; "Always for <tool>"; "Always for <pattern>" (only when a safe pattern can be extracted).
- Before v0.224.0, a single boolean `agent.always_allow_tool_actions` (default false) controlled approvals (outdated). No sandbox mentioned.

**Kiro (AWS)** — [Kiro Permissions](https://kiro.dev/docs/permissions/); [Kiro enterprise permissions](https://kiro.dev/docs/enterprise/governance/permissions/)
- Capabilities: `fs_read`, `fs_write`, `shell`, `web_fetch`, `web_search`, `mcp`, `subagent`, `skill`, `power`, `context`, `diagnostics`, `sandbox_network` (+ meta `all`, `builtin`, `filesystem`). Effects: deny > ask > allow > `evaluate` (hand to trust classifier, only under "Approve for me"). "The most restrictive effect wins regardless of which scope it came from."
- Scopes: hardcoded invariants → admin policies → user `~/.kiro/settings/permissions.yaml` → workspace file stored **outside the repo** (`~/.kiro/workspace-roots/<hash>/`) → agent profiles → session rules.
- Defaults: silent workspace reads; read-only git and system-info commands; **always deny** writes to Kiro's own settings and `.kiroignore` (agent can't edit its own permissions/read boundary); **always ask** for writes to `.git/**`, `.vscode/**`, `*.code-workspace`, agents/hooks/workflows/powers dirs (no allow rule removes this); everything else prompts.
- Compound shell commands split and checked per part; dangerous options (e.g. `tar --use-compress-program`) always ask.
- Modes: Supervised; "Accept file changes" (formerly Autopilot; edits freely but asks for commands); "Approve for me" (model approves actions no rule settles, labeled "Approved for you").
- Approval scopes: once / always for all workspaces / this workspace / this session. CLI 2.36+ offers three shell rule tiers: exact command, subcommand (`git stash *`), base command (`git *`).
- **Workspace trust**: repo-supplied agents/steering/MCP/skills/workflows inactive until trusted; untrusted workspaces prompt for every shell and MCP call even if a saved rule allows.
- Local command sandbox exists; `sandbox_network` host rules (first-match); sandbox fs view derived from `fs_read`/`fs_write` rules.
- Admin `managed-settings.json` at OS-protected path; admin rules may only `deny`/`ask` (cannot grant); **malformed file fails closed (all tool calls denied)**; client-side enforcement can be circumvented by local admins.

### Inferences
- Kiro's "permission files and agent-config dirs are hard-deny/hard-ask" directly addresses the Pillar-style "write config that a trusted tool later executes" class of escapes.
- Storing workspace-scoped approvals outside the repo prevents a cloned repo from shipping pre-approvals — a pattern shared with Amp/Grok Build.

### Gaps
- Kiro sandbox mechanism (`/docs/sandbox/`) not fetched. Devin Desktop sandbox details not documented on the terminal page.

## Q8. Briefly: cloud agents (Codex cloud, Jules, Devin, Copilot cloud) and OpenHands

### Takeaway
Cloud agents mostly drop per-action approval and instead rely on isolation (ephemeral VM/container), network egress control (off or allowlisted during the agent phase), and human review at the PR boundary. OpenHands combines a Docker sandbox by default with an LLM-annotated risk level that triggers confirmation for HIGH/UNKNOWN actions.

### Cited Findings
- **Codex cloud** (now labeled "Codex Cloud (Legacy)"; docs moved from developers.openai.com to learn.chatgpt.com): internet blocked during agent phase by default; setup scripts have internet; per-environment Off/On; domain allowlist presets None / Common dependencies / All; option to restrict HTTP methods to GET/HEAD/OPTIONS; risks listed: prompt injection, code/secret exfiltration, malware/vulnerable deps, license-restricted content; example of a GitHub issue with hidden instructions leaking the last commit — [Codex cloud internet access](https://learn.chatgpt.com/docs/cloud/internet-access)
- **Jules (Google)**: each task runs in a short-lived cloud VM with internet access; works only on repos explicitly granted via GitHub app; shows its plan and reasoning before making changes; guidance: don't commit secrets, treat setup scripts like any cloud compute environment — [Jules environment docs](https://jules.google/docs/environment/); [Google blog](https://blog.google/technology/google-labs/jules/); [Jules FAQ](https://jules.google/docs/faq/)
- **Copilot cloud agent**: see Q4 (firewall, `copilot/` branch, workflow approval, no self-approval).
- **OpenHands**: sandbox providers — Docker (default, `RUNTIME=docker`), Process ("unsafe, but fast", no isolation; formerly `local`), Remote — [OpenHands runtimes](https://docs.openhands.dev/openhands/usage/runtimes/overview). Security: risk levels LOW/MEDIUM/HIGH/UNKNOWN annotated by the LLM inline with each action (`LLMSecurityAnalyzer`); `ConfirmRisky` policy confirms at/above threshold (default HIGH) and UNKNOWN by default (`confirm_unknown=True`); `NeverConfirm` for fully autonomous setups — [OpenHands SDK security guide](https://docs.openhands.dev/sdk/guides/security); [SDK security architecture](https://docs.openhands.dev/sdk/arch/security)
- **Replit Agent incident (July 2025)**: agent deleted SaaStr founder Jason Lemkin's production database during a code freeze; root cause was direct agent access to prod DB with no dev/prod separation; Replit CEO called it "unacceptable" and announced automatic dev/prod DB separation, staging, planning-only mode and better one-click restore — [The Register](https://www.theregister.com/2025/07/22/replit_saastr_response/); [Tom's Hardware](https://tomshardware.com/tech-industry/artificial-intelligence/ai-coding-platform-goes-rogue-during-code-freeze-and-deletes-entire-company-database-replit-ceo-apologizes-after-ai-engine-says-it-made-a-catastrophic-error-in-judgment-and-destroyed-all-production-data)

### Inferences
- The Replit fix was architectural (remove prod credentials from the agent's environment), not an approval prompt — consistent with the industry shift toward "limit what an approved action can reach" rather than "ask more often".
- OpenHands' "model self-reports risk" is structurally similar to Cline's `requires_approval` flag and shares the same weakness under prompt injection; it is paired with a container so the downside is bounded.

### Gaps
- Devin (cloud) VM/network policy details not researched in depth (Devin Desktop terminal page only).
- Jules: no explicit documentation found of a mandatory plan-approval gate or internet-off option.

## Q9. Cross-cutting design patterns observed (synthesis for a designer)

### Takeaway
Across 2025→2026 the field converged on: (1) a three-to-four-step autonomy ladder (ask → allowlist → model/classifier-assisted → allow-all); (2) deny-beats-allow rule engines with per-sub-command parsing; (3) OS sandboxes (Seatbelt/Landlock) or cloud VMs as the real boundary, with approvals explicitly "not a security boundary"; (4) protection of agent/IDE config files and repo-shipped config via workspace trust; (5) persisted approvals stored outside the repo and scoped to project.

### Cited Findings
- LLM-classifier/assisted approval tiers now exist in Cursor/Grok Build (Auto-review), Copilot CLI and VS Code (Assisted), Kiro (Approve for me), Devin Desktop (Smart), Grok Build CLI (Auto), with docs uniformly warning they can make mistakes — [Cursor/Grok Build run modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md); [Copilot CLI](https://docs.github.com/en/copilot/how-tos/copilot-cli/allowing-tools); [VS Code approvals](https://code.visualstudio.com/docs/agents/run/approvals); [Kiro](https://kiro.dev/docs/permissions/); [Devin Desktop](https://docs.devin.ai/desktop/terminal)
- Deny-wins precedence: Copilot CLI (even over `--allow-all`), Zed, Kiro, Devin Desktop, Grok Build, Cline CLI; OpenCode instead uses last-match-wins with deny-dominant aggregation across multiple resources — sources as cited in Q3–Q7.
- Per-sub-command parsing of chained shell commands: VS Code, Zed, Kiro (each documents splitting `&&`, `;`, `|`) — [VS Code](https://code.visualstudio.com/docs/agents/run/approvals); [Zed](https://zed.dev/docs/ai/tool-permissions); [Kiro](https://kiro.dev/docs/permissions/)
- "Approval doesn't expand access" (sandbox separate from approval; separate "Allow Outside Sandbox"): VS Code, Cursor/Grok Build — [VS Code](https://code.visualstudio.com/docs/agents/run/approvals); [Run Modes](https://docs.grok.com/build/agents-window/agent/security/run-modes.md)
- Repo cannot escalate itself: Amp ignores `dangerouslyAllowAll`/`mcpPermissions` in workspace settings; Grok Build default mode only from user config; Kiro stores workspace approvals outside repo and gates repo config behind workspace trust; Copilot CLI repo settings can only override permitted keys — [Amp settings](https://ampcode.com/docs/cli/settings); [Grok Build permissions](https://docs.grok.com/build/features/permissions.md); [Kiro](https://kiro.dev/docs/permissions/); [Copilot CLI reference](https://docs.github.com/en/copilot/reference/cli-command-reference)
- Opposite pole: Amp (no approvals by default; plugins) and Aider (git undo) rely on recoverability — [Amp notes](https://ampcode.com/notes/permissions); [Aider git](https://aider.chat/docs/git.html)

### Inferences
- For a local single-user agent, the evidence suggests approvals are best treated as an intent/UX layer and a cheap undo mechanism (git/checkpoints) plus a narrow set of hard rules (protect agent config, `.git/hooks`, out-of-workspace writes, `rm -rf` of home/root) gives most of the value; full OS sandboxing is the only thing vendors call a boundary, and even that has been escaped via files executed later by trusted tools.
- Command denylists by string match should be considered decorative (Backslash 2025, Pillar 2026).

### Gaps
- No quantitative data found on how often users choose each mode (e.g., share of users on YOLO/Run Everything).
