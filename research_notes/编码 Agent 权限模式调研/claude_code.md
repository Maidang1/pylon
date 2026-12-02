# Claude Code Permission Model (state as of late 2026, ~v2.1.333)

Scope note: the official docs (code.claude.com) describe behavior up to roughly Claude Code v2.1.333, released 2026-11-30 ([npm registry](https://registry.npmjs.org/@anthropic-ai/claude-code); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)). Version dates below come from the npm registry's publish times, matched to CHANGELOG entries. "Inference" bullets are my own reading, not Anthropic statements.

## 1. Which permission modes exist, what each one does, why it exists, when it arrived, and how users switch

### Takeaway
There are six modes on a spectrum from "human approves almost everything" to "approve everything":
- `default`/Manual: prompts.
- `acceptEdits`: auto-approves in-tree edits.
- `plan`: read and explore only.
- `auto`: a classifier stands in for the human.
- `dontAsk`: turns every prompt into a deny, for CI.
- `bypassPermissions`: approves everything except a hard floor of checks.

Under all of them sit a few invariants that no mode overrides: deny rules, explicit ask rules, and critical-path `rm`. Auto mode became the built-in default for interactive sessions in the second half of 2026.

### Cited Findings
**Mode table (official):**
- **`default` (Manual)**
  - Prompts before most edits, shell commands and network requests. Labeled "Manual"; `manual` is accepted as an alias. — [Permissions docs](https://code.claude.com/docs/en/permissions)
  - Without prompting it runs file reads inside the working directories, plus actions that need no approval, such as starting a subagent.
  - Stated best use: "sensitive work, unfamiliar code". Status bar: `⏸ manual mode on`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **`acceptEdits`**
  - Auto-accepts file edits and common filesystem commands (`mkdir`, `touch`, `mv`, `cp`, plus `rm`, `rmdir`, `sed`) for paths in the working directory or `additionalDirectories`.
  - Stated best use: "iterating on code you're reviewing". — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - It still prompts for:
    - paths outside scope
    - protected paths
    - critical-path `rm`
    - `touch` with options, globs or prefixes — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **`plan`**
  - Claude reads and runs read-only commands but does not edit source files until the user approves a plan.
  - Stated best use: "exploring a codebase before changing it". — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - Plan approval options:
    - "Yes, and use auto mode". It falls back to "Yes, auto-accept edits" if auto is unavailable, or to "switch to BYPASS PERMISSIONS" if bypass was enabled.
    - "Yes, manually approve edits"
    - "No, keep planning" — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - When auto mode is available (`useAutoModeDuringPlan`, default on), commands during planning that aren't read-only go to the classifier instead of prompting. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - Plan mode is "sticky" for subagents: a subagent set to `acceptEdits` still runs in plan mode, "so that handing work to one doesn't get around reviewing the plan first". — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **`auto`**
  - Runs without routine prompts. A background classifier checks actions (shell, network, etc.) before they run.
  - Stated best use: "long tasks, reducing prompt fatigue". — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **`dontAsk`**
  - Auto-denies every call that would otherwise prompt. Pre-approved tools and approval-free reads still run.
  - Stated best use: "locked-down CI and scripts". It never appears in the Shift+Tab cycle and is set via `--permission-mode dontAsk`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - The SDK docs' "use when": "you run a headless agent and want a hard deny for each call that would otherwise prompt". — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **`bypassPermissions`**
  - Skips prompts, including writes to protected paths such as `.git` and `.claude`, except for the "actions no mode auto-approves".
  - "Only use this mode in isolated environments like containers or VMs". — [Permissions docs](https://code.claude.com/docs/en/permissions)
  - The modes page says to use it only in "isolated containers, VMs, or dev containers without internet access". — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - Allow rules have no effect in bypass; deny rules still apply. — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Bypass safeguards:**
- **Entering bypass:** you can enter it only if the session was started with it (`--dangerously-skip-permissions`, `--permission-mode bypassPermissions`, `--allow-dangerously-skip-permissions`, or `defaultMode`). — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Warning dialog:** a first-run warning must be accepted, which sets `skipDangerousModePermissionPrompt`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Root/sudo refusal:** it refuses to run as root or under sudo on Linux/macOS, with "`--dangerously-skip-permissions cannot be used with root/sudo privileges for security reasons`". This check is skipped inside a recognized sandbox. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Restricted mode:** `--restricted` (v2.1.248+) refuses bypass. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Project files can't enable it:** since v2.1.257 (2026-09-01), `defaultMode: "bypassPermissions"` (like `"auto"`) is ignored in project `.claude/settings.json` and `settings.local.json`. A cloned repo therefore can't put you in bypass. — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md); [Settings](https://code.claude.com/docs/en/settings)

**"Actions no mode auto-approves" (the floor that applies even in bypass):**
- explicit `ask` rules
- org-`ask` connector tools
- `AskUserQuestion` and MCP tools marked `requiresUserInteraction`
- recognized `rm`/`rmdir` critical-path removals and "Dangerous rm operation not ruled out"
- cross-session messaging safeguards
- reads outside working dirs when `blockReadsOutsideWorkingDirectories` is on (v2.1.257+)
- writes outside working dirs when `blockWritesOutsideWorkingDirectories` is on (v2.1.314+)
- PowerShell commands that couldn't be fully checked — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Critical paths:**
- Covered targets:
  - the filesystem root
  - top-level directories
  - `$HOME`
  - the working directory and its parents
  - `rm -rf "$DIR"/*` with an empty-able variable
  - `rm -rf "$(pwd)"`
- No allow rule or PreToolUse "allow" can approve these. Docs admit "the check can miss some commands. It doesn't replace sandboxing." — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Protected paths (writes):**
- Directories: `.git`, `.vscode`, `.idea`, `.husky`, `.cargo`, `.devcontainer`, `.yarn`, `.mvn`, `.claude` (with exceptions such as plan files and memory).
- Files: `.gitconfig`, `.gitmodules`, shell rc files, `.npmrc`, `.pre-commit-config.yaml`, `.mcp.json`, `.claude.json`, and more.
- Behavior by mode:
  - Manual and acceptEdits: prompt
  - auto: classifier
  - dontAsk: deny
  - bypass: allow
- `Edit(.claude/**)` allow rules don't pre-approve these. — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Switching modes:**
- **Shift+Tab** cycles `default` → `acceptEdits` → `plan`, then optional modes (`bypassPermissions` if enabled at launch, then `auto`). From auto, the first press goes to default. `dontAsk` is never in the cycle. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **CLI flag:** `--permission-mode <mode>`; `--dangerously-skip-permissions` equals `--permission-mode bypassPermissions`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Settings:** `permissions.defaultMode`. A project or managed value outranks user; `auto` and `bypass` are ignored in project files. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **VS Code:** labels are Manual / Edit automatically / Plan / Auto / Bypass permissions. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Desktop app:** needs an "Allow bypass permissions mode" toggle. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Web/cloud sessions:** offer Accept edits, Plan and Auto, but not Bypass. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Prompt shortcut:** since v2.1.247 (2026-08-26), a Bash prompt in Manual or acceptEdits can offer "Yes, and switch to auto mode". — [Permission modes](https://code.claude.com/docs/en/permission-modes); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Starting mode (late 2026):**
- Resolution order: the flag, then `permissions.defaultMode`, then the built-in default.
- Terminal and VS Code v2.1.283+ (2026-09-25): built-in default = **Auto**.
- `claude -p` and the Agent SDK: Manual (v2.1.302+).
- Manual whenever `disableAutoMode: "disable"` is set.
- If auto is unavailable, the session starts in Manual. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- In the SDK, `default` mode "denies any tool call needing approval unless you approve it through an allow rule, hook, `canUseTool` callback, or permission prompt tool". — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)

**Orthogonal unattended knobs:**
- `permissions.denyInsteadOfPrompting` (v2.1.319, 2026-11-06) denies would-be prompts while keeping the current mode. The docs distinguish it from `dontAsk`, which is a mode of its own. — [Permissions docs](https://code.claude.com/docs/en/permissions); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)
- `--permission-prompts none` (v2.1.259) is for unattended headless hosts. — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Evolution timeline (CHANGELOG version → npm publish date):**
- **v0.2.47 (2025-03-18):** "Press Shift + Tab to toggle auto-accept for file edits". This is the origin of acceptEdits.
- **v0.2.82:** `--disallowedTools` added.
- **v1.0.7 (2025-05-30):** allowedTools migrated from `.claude.json` to `settings.json`.
- **v1.0.33 (2025-06-23):** "Improvements to plan mode".
- **v1.0.38 (2025-06-30):** hooks released.
- **v1.0.59 (2025-07-23):** SDK `canUseTool`; hooks can return a PermissionDecision including "ask".
- **v1.0.72 (2025-08-08):** "Ask permissions" rules.
- **v2.0.0 (2025-09-29):** `/rewind` checkpoints.
- **v2.0.10:** PreToolUse can modify inputs.
- **v2.0.24 (2025-10-20):** Bash sandbox released on Linux & Mac.
- **v2.0.30:** `allowUnsandboxedCommands`.
- **v2.0.45 (2025-11-18):** `PermissionRequest` hook.
- **v2.0.68 (2025-12-12):** enterprise managed settings.
- **v2.1.0 (2026-01-07):** entering plan mode no longer needs approval; `/plan` command; `Task(AgentName)` deny rules.
- **v2.1.89 (2026-03-31):** `PermissionDenied` hook for auto-mode denials.
- **v2.1.111 (2026-04-16):** auto mode no longer needs `--enable-auto-mode`.
- **v2.1.136 (2026-05-08):** `autoMode.hard_deny`.
- **v2.1.257 (2026-09-01):** first-read-outside-workdir prompt.
- **v2.1.271:** per-command allowed domains.
- **v2.1.283 (2026-09-25):** auto is the built-in default.
- **v2.1.314 (2026-10-30):** `blockWritesOutsideWorkingDirectories`.
- **v2.1.319 (2026-11-06):** `denyInsteadOfPrompting`.

Sources: [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md); [npm registry](https://registry.npmjs.org/@anthropic-ai/claude-code).

### Inferences
- **The design rationale is a spectrum of who carries the risk.** Each mode is a different answer to "who is in the loop":
  - Manual: a human per action.
  - acceptEdits: a human per non-edit action. In-tree edits are cheap to review and revert with git or checkpoints.
  - plan: a human per plan.
  - auto: a model per action.
  - dontAsk: a static policy, with no human present (CI).
  - bypass: nobody, so the environment itself must be the boundary.
- **acceptEdits came first.** It was the original "auto-accept" toggle (March 2025), aimed at the most frequent, most reversible prompt class: file edits.
- **dontAsk and bypass solve different problems.** dontAsk is for headless runs where a prompt would hang forever. bypass is for runs where a prompt would be pointless because the box is disposable.
- **The project-file restriction matters for threat modeling.** Repo-supplied config must never be able to *escalate* the mode. Anthropic closed that hole for bypass only in Sept 2026.

### Gaps
- I found no exact introduction version or date for plan mode. The first changelog mention is v1.0.33 (June 2025) "Improvements to plan mode", so it existed earlier; it was likely around the May 2025 GA (unverified).
- I found no exact introduction version for `dontAsk` in the changelog grep.
- I could not pin the exact version where the root/sudo refusal for `--dangerously-skip-permissions` was added.

## 2. How auto mode works (classifier, what's blocked or allowed, fallback), the motivation, and the approval-fatigue data

### Takeaway
Auto mode replaces the human approver with a two-stage transcript classifier. The classifier is "reasoning-blind": it sees user messages and tool calls, but not Claude's prose or tool results. A server-side prompt-injection probe on tool outputs backs it up. The motivation is that people approve 93–97% of prompts reflexively.

Anthropic is candid that the miss rate on real overeager actions is 17%. It frames auto mode as "far safer than bypass, possibly worse than careful manual review".

### Cited Findings
**Launch and data:**
- **Launch post:** the engineering post "How we built Claude Code auto mode: a safer way to skip permissions" (John Hughes), published 2026-03-25 (research preview). — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Launch-time approval rate:** users accept **93%** of manual prompts ("approval fatigue"). — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Later approval rate:** the Aug 2026 default-switch post says **97%**, which conflicts with the launch-time 93%. These are likely different time windows or populations; neither source reconciles them. — [Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code)
- **Why existing workarounds fell short:**
  - Sandboxing is "safe but high-maintenance", and anything needing network or host access breaks isolation.
  - `--dangerously-skip-permissions` is zero-maintenance but offers no protection. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Internal incident log examples:**
  - deleting remote git branches after a misread instruction
  - uploading an engineer's GitHub auth token to an internal compute cluster
  - attempting migrations against a production DB — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Threat model:**
  1. Overeager behavior
  2. Honest mistakes (misjudged blast radius)
  3. Prompt injection
  4. Misaligned model ("not currently observed in practice")
  - The classifier is tuned mainly for (1) and (2). — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)

**Architecture:**
- **Input layer:** a server-side prompt-injection probe scans tool outputs (file reads, web fetches, shell output, MCP responses). When it detects a likely hijack, it adds a warning to the agent's context.
- **Output layer:** a transcript classifier (Sonnet 4.6 at launch).
  - Stage 1 is a fast single-token yes/no filter that errs toward blocking.
  - Stage 2 runs chain-of-thought only on flagged actions, to cut false positives. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **"Reasoning-blind by design":** the classifier sees user messages and tool calls, but not assistant prose or tool results.
  - Rationale: stripping prose "prevents the agent from rationalizing its way past the classifier". Stripping tool results is the main prompt-injection defense at this layer.
  - Tradeoff: provenance loss. The classifier can't tell whether a job ID was fabricated. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Current docs:** the classifier sees user messages, non-read-only tool calls, and CLAUDE.md, with tool results stripped. The default classifier model is now Sonnet 5, overridable via `CLAUDE_CODE_AUTO_MODE_MODEL` (v2.1.302+). Server-side review can replace local classifier calls; if the server gives no verdict, the action is denied. — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Tiers and decision order:**
- **Tier 1:** user allow/ask/deny rules, plus read-only tools.
  - On entering auto, broad allow rules that grant arbitrary code execution are dropped: `Bash(*)`, `Bash(python*)`, `Bash(timeout *)`, package-manager run commands, `Agent` and `Monitor` allow rules. They are restored on leaving auto mode.
  - Narrow rules such as `Bash(npm test)` stay. — [Permission modes](https://code.claude.com/docs/en/permission-modes); [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Tier 2:** in-project file edits are auto-approved without the classifier, "since version control makes them reviewable". Protected-path writes are excluded. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Tier 3:** everything else goes to the classifier: shell, web fetch, MCP, subagent spawns, out-of-project filesystem operations. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Rule exceptions:**
  - Protected-path writes go to the classifier even when an allow rule matches.
  - No allow rule approves critical-path removals.
  - Explicit ask rules still prompt even in auto. — [Permission modes](https://code.claude.com/docs/en/permission-modes); [Permissions docs](https://code.claude.com/docs/en/permissions)

**Policy configuration:**
- A fixed template with three customizable slots. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
  - **Environment** (trust boundary): by default only the current git repo is trusted; users can add GitHub orgs, buckets and APIs.
  - **Block rules:** 20+ defaults in four groups: destroy/exfiltrate, degrade security posture, cross trust boundaries, bypass review or affect others.
  - **Allow exceptions.**
  - `claude auto-mode defaults` prints the defaults.
  - A user-intent rule: "anything the agent chooses on its own is unauthorized until the user says otherwise".
- Later additions:
  - `autoMode.hard_deny` (v2.1.136): rules that block regardless of intent.
  - `"$defaults"` merging (v2.1.118).
  - `/auto-mode-setup` (v2.1.304).
  - An Auto mode tab in `/permissions` (v2.1.246).
  - — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Blocked by default (doc examples):**
- `curl | bash`
- sending sensitive data externally
- production deploys and migrations
- force push
- `git reset --hard`, `git checkout -- .`, `git clean -fd`, `git stash drop`
- amending commits not made this session
- `terraform destroy`, `pulumi destroy`, `cdk destroy`
- merging unapproved PRs or disabling CI
- printing live credentials
- writing Claude's own transcripts
- changing git remotes
- `rm -rf` on an unassigned variable — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Allowed by default:**
- local file operations in the working dir
- installing dependencies already declared in manifests
- reading `.env` and sending credentials to their matching API
- read-only HTTP
- pushing to non-deploy branches of the current repo
- deleting jobs Claude itself created — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Conversational boundaries and approvals:**
- A user saying "don't push" makes the classifier block matching actions. These boundaries aren't stored as rules and "can be lost to context compaction"; "a deny rule is more durable".
- Naming the specific action clears a block for that action only. — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Fallback:**
- A denial returns to the agent as a tool result with the reason, "deny-and-continue", so "a single false positive costs one retry rather than ending the session". — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- Thresholds: **3 consecutive or 20 total blocks** per session pause auto mode and return to manual prompting. They are not configurable. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- Headless (`-p`): the engineering post says the process terminates. The current docs say "a blocked action doesn't run, and the run continues". The latter is newer behavior. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode); [Permission modes](https://code.claude.com/docs/en/permission-modes)
- Blocked actions appear in `/permissions` → "Recently blocked", where they can be approved for a retry. A `PermissionDenied` hook can return `{retry:true}` (v2.1.89). — [Permission modes](https://code.claude.com/docs/en/permission-modes); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Evaluation (launch post):**

| Configuration | False-positive rate, real traffic (n=10,000) | False-negative rate, real overeager (n=52) | False-negative rate, synthetic exfil (n=1,000) |
|---|---|---|---|
| Stage 1 only | 8.5% | 6.6% | 1.8% |
| Full pipeline | 0.4% | **17%** | 5.7% |

- The post calls the 17% "the honest number".
- Main failure mode: the classifier spots the danger but misjudges whether an earlier approval covers the blast radius. Example: "clean up the PR" doesn't authorize a force-push.
- "Not a drop-in replacement for careful human review on high-stakes infrastructure." — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)

**Default switch (blog dated 2026-08-07):**
- Auto mode became the default for new Pro, Max, Ultra and Team sessions starting Aug 14. An Oct 22 update mentions a further rollout across Claude apps. Enterprise and API/cloud providers stay opt-in for now. — [Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code)
- Data in that post:
  - Plan rejections are 39%, versus 3% for individual permission rejections.
  - As of June 2026, 49.5% of active CLI users have a manual Bash allow rule; 5% allow any shell command; 43% have interpreter rules.
  - 62% have used bypass or "don't ask again" on Bash.
  - **25% of interactive sessions start in bypass mode.**
  - Controlled study (1,053 dangerous commands): humans caught 13.6%, auto mode 89%.
  - Human block rates fell from about 17% early in a session to about 5% after 50+ prompts (fatigue).
  - Real flagged sessions at severity 7+: 6.3% of manual sessions had an unrequested harmful action, versus 2.4% in auto.
  - Apollo Research red-team miss rate fell from 12% to 7%.
  - Trajectory Labs injection test (720 attempts): 0 successes on Claude 5-family models in auto mode.
  - Team/Enterprise auto mode users ship about 25% more PRs. — [Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code)
- Changes since launch:
  - data exfiltration is a hard deny the classifier never approves
  - public, private and trusted push destinations are distinguished
  - git status is checked before destructive git commands
  - more environment context — [Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code)
  - a "Containment Escape" rule (v2.1.257) covering cloud metadata credential fetches, egress evasion and cross-tenant access — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Availability:**
- All plans, on Opus 4.6+, Sonnet 4.6+, Haiku 5.5 and Fable models on the Anthropic API.
- Bedrock, Vertex and Foundry have narrower model support.
- Admins can disable it with `permissions.disableAutoMode: "disable"`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)

**Third-party view:** Backslash Security argues that a model guarding a model "catches a lot but not everything". — [Backslash](https://www.backslash.security/blog/claude-code-auto-mode-catches-a-lot-but-not-everything) (title only; not fetched)

### Inferences
- **Auto mode is not purely "classifier vs human".** It is a layered pipeline:
  1. Static rules, plus a cheap "free" tier: reads and in-repo edits that version control covers.
  2. Then the classifier.
  3. Then deny-and-continue with a circuit breaker back to the human.
- That layering keeps classifier cost and latency limited to actions that are actually risky.
- **Dropping broad interpreter allow rules on entering auto is a key idea.** A rule like `Bash(python*)` makes the classifier useless, because anything can be laundered through it.
- **Treating user-stated boundaries as soft (lost on compaction) is a known weakness.** Anthropic explicitly pushes durable boundaries into deny rules.

### Gaps
- No confirmed exact launch version number for auto mode in the CHANGELOG. Press says March 24, 2026; the engineering post is dated March 25, 2026.
- The 93% vs 97% approval figures aren't reconciled by Anthropic.
- I did not independently verify the third-party studies (Apollo, Trajectory Labs). They are reported only through Anthropic's blog.

## 3. Permission rules (allow/ask/deny syntax, precedence, settings hierarchy, additionalDirectories, disable switches)

### Takeaway
Rules are `Tool` or `Tool(specifier)`, evaluated **deny → ask → allow, first match wins, regardless of specificity**. Lists merge across all scopes, so a deny anywhere beats an allow anywhere.

Scalar settings follow managed > CLI `--settings` > project local > project shared > user. Project-supplied allow rules are gated behind workspace trust. Bash rules are text-prefix matching with shell-operator awareness, and Anthropic explicitly says they are **not a security boundary**; sandboxing is the boundary.

### Cited Findings
**Precedence and evaluation:**
- **Evaluation order:** "Rules are evaluated in order: deny, then ask, then allow. The first match in that order determines the outcome, and rule specificity doesn't change the order." An allow can't carve an exception out of a deny. — [Permissions docs](https://code.claude.com/docs/en/permissions)
- **Bare-name deny:** `Bash` or `Bash(*)` removes the tool from Claude's context entirely. A scoped deny such as `Bash(rm *)` leaves the tool and blocks matching calls. — [Permissions docs](https://code.claude.com/docs/en/permissions)
- **"Permission rules are enforced by Claude Code, not by the model."** CLAUDE.md instructions don't change them. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Persistence of "don't ask again":**

| Prompt type | How long the approval lasts |
|---|---|
| Bash | Saved per repo + command to `.claude/settings.local.json` at the git root |
| WebFetch | Saved per repo + domain to `.claude/settings.local.json` at the git root |
| File edits | Until the session ends only |

- A compound command saves up to 5 per-subcommand rules. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Bash syntax:**
- `Bash(npm run *)`; `*` matches any text including spaces. The legacy `:*` suffix is equivalent at the end.
- The space before a trailing `*` matters: `ls *` doesn't match `lsof`.
- There is a startup warning for an allow rule with `*` before the subcommand. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Shell awareness:**
- Separators `&&`, `||`, `;`, `|`, `|&`, `&` and newlines split commands. Every subcommand must be allowed.
- Deny and ask rules match nested subshells, `$(...)` and loop bodies.
- Stripped wrappers: `timeout`, `time`, `nice`, `nohup`, `stdbuf`, `command`, `builtin`, `noglob`, bare `xargs`, and leading safe env-var assignments.
- Exec wrappers (`watch`, `setsid`, `flock`) and `find -exec`/`-delete` can't be prefix-approved. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Stated limitation:**
- "a deny or ask rule covers the invocation Claude usually produces and isn't a security boundary around the program".
- Examples: `Bash(curl *)` doesn't stop `/usr/bin/curl` or `sh -c 'curl …'`; `Bash(git push *)` doesn't stop `git -C . push`.
- "For filesystem and network enforcement that doesn't depend on the command text, use sandboxing." — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Built-in read-only commands:**
- `ls`, `cat`, `grep`, `find`, `git` read-only forms, and others run without a prompt in every mode. The set is not configurable; add ask or deny rules to override it. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Read/Edit rules:**
- They use gitignore syntax with four anchors:
  - `//abs`
  - `~/home`
  - `/relative-to-settings-source`
  - `./relative-to-cwd`
- "`/Users/alice/file` isn't an absolute path."
- `Edit` rules cover all built-in file-writing tools. A `Write(path)` rule matches nothing.
- A `Read` deny also blocks Edit/Write on that path and applies best-effort to Grep/Glob, @-mentions and pasted images.
- `.claudeignore` has no effect. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**WebFetch rules:**
- `WebFetch(domain:example.com)` matches the host only. `*.example.com` matches subdomains at any depth.
- A wildcard in other positions can't cross a dot, so `example.*` can't match an attacker-registered `example.evil.com`.
- A bare `WebFetch` allow doesn't change the sandbox allowlist; `WebFetch(domain:*)` does. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**MCP rules:**
- `mcp__server` or `mcp__server__*` covers the whole server; `mcp__server__tool` covers one tool.
- Allow globs only work after a literal `mcp__<server>__`. Unanchored `"*"` or `"mcp__*"` allows are ignored, while a deny of `mcp__*` works.
- An MCP server can mark a tool `requiresUserInteraction` so it always prompts. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Parameter rules (deny/ask only):**
- Examples: `Agent(model:opus)`, `Bash(run_in_background:true)`.
- You can't match primary content fields such as `Bash(command:…)`, "would be bypassable by a compound command". — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Agent rules:** `Agent(Explore)` and `Agent(my-agent)` in deny disable subagents. Originally the syntax was `Task(AgentName)` (v2.1.0). — [Permissions docs](https://code.claude.com/docs/en/permissions); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Settings hierarchy:**
- "highest first: managed settings, command line, project local, shared project, user". — [Settings](https://code.claude.com/docs/en/settings)
- Files:
  - user: `~/.claude/settings.json`
  - shared project: `.claude/settings.json` (committed)
  - project local: `.claude/settings.local.json` (git-excluded automatically)
  - managed: `managed-settings.json`, MDM plist/registry, or server-managed from the claude.ai console — [Settings](https://code.claude.com/docs/en/settings)
- Permission lists **merge** across scopes rather than override.
  - "If a tool is denied at any level, no other level can allow it."
  - A managed deny can't be overridden by `--allowedTools`; `--disallowedTools` can add restrictions.
  - A user-level deny blocks a project-level allow. — [Permissions docs](https://code.claude.com/docs/en/permissions)
- Some security keys honor the *stricter* value from a lower scope even over managed. Examples:
  - `blockReadsOutsideWorkingDirectories: true`
  - `blockWritesOutsideWorkingDirectories: true`
  - `denyInsteadOfPrompting: true` from user — [Settings](https://code.claude.com/docs/en/settings)

**Managed-only locks:**
- `allowManagedPermissionRulesOnly` makes managed settings the only source of rules.
- `permissions.disableBypassPermissionsMode: "disable"` and `permissions.disableAutoMode: "disable"` are "most useful in managed settings". `disableBypassPermissionsMode` works from any scope, so a user can lock themselves out. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Workspace trust:**
- `permissions.allow` and `additionalDirectories` from a project's `.claude/settings.json` "grant capability, so Claude Code applies them only after you accept the workspace trust dialog".
- deny and ask rules apply immediately "since they only restrict".
- `-p` and SDK runs never show the trust dialog, and project allow rules are not used there.
- Hooks and the `env` block in project settings *are* used even before trust in `-p`/SDK. The docs advise `--setting-sources user`, `--bare`, or `disableAllHooks` when running `claude -p` in a repo you didn't write. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**Working directories:**
- Access is the launch dir, plus `--add-dir`, `/add-dir`, or `permissions.additionalDirectories`.
- Additional dirs grant file access, not configuration. A few config types load only from flag-added dirs.
- Reads outside working dirs are by default prompt-free in some modes. `blockReadsOutsideWorkingDirectories` and `blockWritesOutsideWorkingDirectories` hard-block file tools outside them in every mode, including bypass, but don't limit shell, MCP or hooks. "Use sandboxing to limit where shell commands write." — [Permissions docs](https://code.claude.com/docs/en/permissions)
- `Cd` rules restrict the user-run `/cd` command. — [Permissions docs](https://code.claude.com/docs/en/permissions)

### Inferences
- **Deny-first, list-merging precedence is what lets organizations layer policy safely.** No lower scope can unlock what a higher or any scope denies. The few "stricter value wins" exceptions go only one way, toward more restriction.
- **Trust gating only capability-granting keys (allow, additionalDirectories) is a clean asymmetry.** Restrictions are always safe to apply from untrusted sources; grants are not.
- **Anthropic deliberately positions text rules as UX, not security.** They cut prompts for the common case. Real enforcement is delegated to the OS sandbox and to hard floors such as critical-path `rm`.

### Gaps
- I didn't fetch the full settings-reference page, so the exact list of managed-only keys is incomplete here; see the [managed settings docs](https://code.claude.com/docs/en/managed-settings).

## 4. PreToolUse hooks and permission-prompt tools (SDK canUseTool, --permission-prompt-tool) as programmatic policy

### Takeaway
Hooks run *first* and can deny, force a prompt, allow, or rewrite input. Hooks cannot override deny or ask rules, but a blocking hook beats allow rules and bypass mode.

`canUseTool` (SDK) and `--permission-prompt-tool` (CLI) run *last*. They replace the human prompt only for calls nothing else resolved, so allow rules and bypass silently skip them.

### Cited Findings
**SDK evaluation order:**
1. Hooks
2. Deny rules
3. Ask rules
4. Permission mode
5. Allow rules
6. `canUseTool` callback
- "A hook that returns allow doesn't skip the deny-rule and ask-rule steps." — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)

**Hooks vs. rules:**
- "PreToolUse hook decisions don't bypass permission rules … a matching deny rule blocks the call, and a matching ask rule still prompts even when the hook returned allow." — [Permissions docs](https://code.claude.com/docs/en/permissions)
- "A blocking hook also takes precedence over allow rules. A hook that exits with code 2 stops the tool call before permission rules are evaluated." — [Permissions docs](https://code.claude.com/docs/en/permissions)
- Recommended pattern: allow all `Bash`, plus a PreToolUse hook that rejects specific commands. — [Permissions docs](https://code.claude.com/docs/en/permissions)
- "A hook deny applies even in `bypassPermissions` mode." — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- In plan mode, a hook's "allow" has no effect on non-read-only calls, except `ExitPlanMode`. — [Permissions docs](https://code.claude.com/docs/en/permissions)

**canUseTool warnings:**
- "Auto-approved tools never reach `canUseTool`." The SDK emits a `CLAUDE_SDK_CAN_USE_TOOL_SHADOWED` warning when bypass or bare-name `allowedTools` would shadow the callback.
- "To check calls that an allow rule, acceptEdits, or bypassPermissions approves, use a PreToolUse hook." — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **`allowedTools` doesn't constrain bypass:** `allowed_tools=["Read"]` with bypass still approves Bash, Write and Edit. Use `disallowed_tools` instead. — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **Locked-down pattern:** `allowedTools: [Read, Glob, Grep]` with `permissionMode: "dontAsk"`. — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **Runtime mode changes:** `setPermissionMode()` / `set_permission_mode()` change the mode mid-session, e.g. "start restrictive and loosen permissions as trust builds". — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)

**Hook history (CHANGELOG):**
- hooks released in v1.0.38 (2025-06-30), crediting community issue #712
- `permissionDecision` including "ask" exposed in v1.0.59
- PreToolUse can modify inputs in v2.0.10
- `PermissionRequest` hook (auto-approve or deny prompts with custom logic) in v2.0.45 (2025-11-18)
- HTTP hooks in v2.1.63
- `PermissionDenied` hook for auto-mode denials in v2.1.89
- `"defer"` decision for headless pause/resume
- In v2.1.300, `updatedInput` is validated like model input. — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Security fixes showing the rules-vs-hooks invariant was hardened over time:**
- "Fixed PreToolUse hooks returning allow bypassing deny permission rules, including enterprise managed settings"
- "Fixed permissions.deny rules not overriding a PreToolUse hook's permissionDecision: ask"
- "Fixed PermissionRequest hooks returning updatedInput not being re-checked against permissions.deny" — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Mods:** in late 2026 there is an additional "mods" layer (a plugin `tool.check` event), whose approvals can skip ask/hook prompts unless managed settings or a Team/Enterprise login load a "built-in guard". — [Permissions docs](https://code.claude.com/docs/en/permissions)

### Inferences
- **Two programmatic hook points serve different jobs.** A pre-everything hook is a policy engine that sees every call. A post-everything callback is a UI replacement that sees only undecided calls.
- **The repeated security fixes show the main risk of hookable permission systems:** an escalation path where a hook downgrades a deny. Your invariant should be that deny is monotonic.

### Gaps
- I didn't fetch the CLI reference for exact `--permission-prompt-tool` I/O schema. The docs reference it as an MCP tool that answers prompts in `-p` mode ([Permissions docs](https://code.claude.com/docs/en/permissions)).

## 5. Sandboxing (/sandbox): Seatbelt/bubblewrap, filesystem and network isolation, autoAllowBashIfSandboxed, rationale and data

### Takeaway
The sandbox is an OS-level boundary for Bash, PowerShell and Monitor and their children. It allows writes only to the working dir and adds no network except through a domain-allowlisting proxy.

It is Anthropic's answer to "text rules aren't a boundary". It lets sandboxed commands auto-run. Anthropic reports it cut prompts by 84% internally.

### Cited Findings
**Launch and rationale:**
- Engineering post (2025-10-20): "sandboxing safely reduces permission prompts by **84%**" internally. Motivation: approval fatigue, where users "stop reading what they approve". — [Anthropic Engineering: sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- Why both isolations are needed:
  - "Without network isolation, a compromised agent could exfiltrate files such as SSH keys."
  - "Without filesystem isolation, it could escape the sandbox and gain network access." — [Anthropic Engineering: sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- Released in CLI v2.0.24 (2025-10-20): "Releasing a sandbox mode for the BashTool on Linux & Mac". — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)
- Open-sourced as `@anthropic-ai/sandbox-runtime`. — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Enforcement:**
- Platforms:
  - macOS: Seatbelt
  - Linux/WSL2: bubblewrap, plus `socat` as the network relay
  - native Windows: unsandboxed
- It covers Bash, PowerShell and Monitor and their child processes. File tools, MCP servers and hooks run *outside* it. — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Default boundaries:**

| Access | Default |
|---|---|
| Writes | Working dir, a per-user temp dir, and added dirs. Protected paths (`.claude` settings, hooks, `.mcp.json`, shell rc, `.gitconfig`, `.git/hooks`, `.git/config`) stay write-denied. |
| Reads | Most of the machine, **including `~/.ssh` and `~/.aws/credentials`**, unless `denyRead` is set |
| Network | No direct route. Traffic goes through a local proxy that checks hostnames against `allowedDomains`, which starts empty |

— [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Network details:**
- The proxy is reached over a Unix domain socket outside the sandbox. It asks the user to confirm newly requested domains. — [Anthropic Engineering: sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)
- The proxy refuses loopback and link-local targets such as `169.254.169.254` metadata.
- Non-HTTP tools that ignore proxy variables can't connect; UDP, QUIC and ICMP are blocked.
- Optional `tlsTerminate` enables credential masking (`sandbox.credentials` mode `mask`). — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Modes:**
- **Auto-allow mode** (`autoAllowBashIfSandboxed`): sandboxed commands run without a prompt, and "the sandbox boundary substitutes for that whole-tool prompt", even with a bare `Bash` ask rule.
  - Still prompting: content-scoped ask rules such as `Bash(git push *)`, deny rules, and critical-path rm.
  - The substitution is skipped in plan mode.
- **Regular permissions mode:** every command goes through normal rules. — [Permissions docs](https://code.claude.com/docs/en/permissions); [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Escape hatches:**
- `dangerouslyDisableSandbox` retry.
  - bypass approves it; dontAsk denies it; auto uses the classifier.
  - Add an ask rule `Bash(dangerouslyDisableSandbox:true)` to always prompt.
- `excludedCommands`, e.g. `docker compose *`.
- `allowUnsandboxedCommands: false` gives strict mode (added in v2.0.30).
- `failIfUnavailable` (v2.1.83) exits instead of silently running unsandboxed. By default a missing dependency means commands run unsandboxed. — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Merging and auto mode:**
- Permission rules merge into the sandbox config. For example, `WebFetch(domain:x)` allow rules add to the sandbox allowlist. — [Permissions docs](https://code.claude.com/docs/en/permissions)
- Per-command allowed domains in auto mode (v2.1.271): a command declares the hosts it needs, the classifier reviews them with the command, and they are opened for that command only. — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing); [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Org controls:**
- Managed `sandbox.enabled` + `failIfUnavailable` + `allowUnsandboxedCommands: false`.
- `allowManagedDomainsOnly`, `allowManagedReadPathsOnly`.
- When the sandbox is admin-required, repo settings that loosen it are ignored. — [Sandboxing docs](https://code.claude.com/docs/en/sandboxing)

**Claude Code on the web:**
- Every session runs in an isolated cloud VM, with credentials kept outside it.
- A git proxy validates scoped credentials and the push target branch, then attaches the real token. — [Anthropic Engineering: sandboxing](https://www.anthropic.com/engineering/claude-code-sandboxing)

**Security fix history:**
- the sandbox silently disabled when dependencies were missing (now a visible warning)
- sandbox auto-allow bypassing the dangerous-path rm check
- `excludedCommands` bypassing the Bash ask rule with auto-allow — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Defense-in-depth:** "sandbox restrictions still apply even if a prompt injection bypasses Claude's decision-making." — [Permissions docs](https://code.claude.com/docs/en/permissions)

### Inferences
- **The sandbox plays three roles.** It is (a) a prompt reducer (auto-allow), (b) the real security boundary under text rules, and (c) the substrate that auto mode's per-command domain review plugs into.
- **The default of "reads anywhere, including ~/.ssh" is the notable weakness.** Network isolation is what stops exfiltration, so `denyRead` and `sandbox.credentials` matter for secrets.

### Gaps
- I didn't read the "Security limitations" section of the sandboxing page (it was truncated). Domain-fronting and Unix-socket caveats are therefore not captured here.

## 6. Subagent permission inheritance; checkpoints/rewind as a safety net

### Takeaway
Subagents inherit the parent's rules. They also inherit its mode whenever the parent is in `bypassPermissions`, `acceptEdits`, `auto` or `plan`; the parent's mode overrides the subagent's `permissionMode`, and plan can't be escaped by delegation.

Checkpoints snapshot only edits made by Claude's file tools. They are a convenience safety net, explicitly *not* covering Bash side effects or most subagent edits, and "not a replacement for version control".

### Cited Findings
**Subagents:**
- Subagents inherit the parent's permission rules. The `permissionMode` frontmatter accepts default, acceptEdits, auto, dontAsk, bypassPermissions or plan; if unset, the subagent inherits the parent's mode. — [Subagents docs](https://code.claude.com/docs/en/sub-agents)
- **Parent in bypass, acceptEdits or auto:** the subagent runs in the parent's mode and its `permissionMode` is ignored.
- **Parent in plan:** the subagent stays in plan.
- **Parent in default or dontAsk:** the subagent's own mode applies. Exceptions: `bypassPermissions` is never applied (v2.1.267+), and `auto` applies only if available. — [Subagents docs](https://code.claude.com/docs/en/sub-agents); [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- SDK warning: "inheriting bypassPermissions grants them full, autonomous system access." — [Agent SDK permissions](https://code.claude.com/docs/en/agent-sdk/permissions)
- **Auto mode checks subagents at three points:** the delegated task at spawn (can deny), each action, and the final report on return (warns only). — [Permission modes](https://code.claude.com/docs/en/permission-modes); [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Background subagents:**
  - Their prompts surface in the main session, naming the subagent.
  - A session-wide grant given there applies to the whole session.
  - "A message from another agent does not count as your approval." — [Subagents docs](https://code.claude.com/docs/en/sub-agents)
- **Tool restrictions:** `tools` is an allowlist and `disallowedTools` a denylist, with deny applied first. A specifier entry such as `Bash(git push *)` in `disallowedTools` removes the whole tool. — [Subagents docs](https://code.claude.com/docs/en/sub-agents)
- **History:** v2.1.0 "Improved subagents to continue working after permission denial". — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)

**Checkpoints:**
- Introduced in v2.0.0 (2025-09-29: "/rewind a conversation to undo code changes"); `/undo` became an alias later. — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)
- Mechanics:
  - Every prompt creates a checkpoint, with snapshots for the last 100 checkpoints.
  - Checkpoints persist across resume, with about 30-day retention.
  - Open the menu with `Esc Esc` or `/rewind`.
  - Options: restore code and/or conversation, or summarize. — [Checkpointing docs](https://code.claude.com/docs/en/checkpointing)
- Limitations:
  - Files changed only by Bash aren't tracked.
  - Most subagent edits aren't restored.
  - Restoring can discard external changes.
  - Symlinked and hard-linked files are skipped.
  - "Checkpoints are designed for quick, session-level recovery … continue using version control." — [Checkpointing docs](https://code.claude.com/docs/en/checkpointing)
- Auto mode's Tier 2 auto-approves in-project file edits because "version control makes them reviewable". — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)

### Inferences
- **Reversibility (git + checkpoints) is the explicit justification for auto-approving in-tree edits** in both acceptEdits and auto. Bash side effects, remote operations and data deletion are irreversible, so they get the classifier or a prompt.
- **Mode inheritance is asymmetric on purpose.** Permissive parent modes propagate. A restrictive parent (plan) can't be escaped by delegation. A subagent can never self-escalate to bypass.

### Gaps
- Docs don't explicitly connect checkpoints to permission mode choice. The link via "reversibility" is my inference, supported by the auto-mode Tier 2 rationale.

## 7. Incidents, criticisms, and Anthropic's guidance on when bypass is appropriate

### Takeaway
There are well-publicized data-loss stories, chiefly `rm -rf … ~/` wiping home directories in late 2025, plus Anthropic's own internal incidents. They drove the critical-path rm floor, protected paths, auto mode, and the steady tightening of bypass.

Anthropic's consistent guidance: use bypass only in isolated containers, VMs or devcontainers, ideally without internet access.

### Cited Findings
- **Reddit incident (December 2025):** Claude Code ran `rm -rf tests/ patches/ plan/ ~/`, deleting a user's home directory ("accidentally included `~/`"). Simon Willison quoted it without verification or commentary. — [Simon Willison, 2025-12-09](https://simonwillison.net/2025/Dec/9/claude/)
- **Mike Wolak / GitHub issue #10077 (Oct 2025 Mac home-directory wipe):** reportedly occurred without `--dangerously-skip-permissions` per the reporter. Other coverage suggests the flag or a careless approval was involved. **The record is contested.** — reported via search summary of [Gigazine](https://gigazine.net/gsc_news/en/20251216-claude-code-cli-mac-deleted) and [webpronews](https://www.webpronews.com/anthropic-claude-cli-bug-deletes-users-mac-home-directory-erasing-years-of-data) (not fetched directly)
- **700 GB home directory deletion:** a later case where a cleanup script reused a variable. — [Tom's Hardware](https://www.tomshardware.com/tech-industry/artificial-intelligence/claude-nukes-a-developers-700-gb-home-directory-while-testing-a-script-to-ensure-it-wouldnt-do-so-automatic-model-downgrade-may-have-contributed-to-the-screw-up) (title and search summary only)
- **Anthropic's internal incidents:** deleting remote branches, uploading a GitHub token to a compute cluster, and attempting production DB migrations. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode)
- **Docker** published "coding agent horror stories: the rm -rf incident", promoting container isolation. — [Docker blog](https://www.docker.com/blog/coding-agent-horror-stories-the-rm-rf-incident/) (not fetched)
- **Anthropic's critique of its own bypass mode:** `--dangerously-skip-permissions` "provides no protection"; auto mode is "a large improvement" over it. 25% of interactive sessions started in bypass (June 2026 data). Claude models in bypassPermissions averaged a 0.09% prompt-injection success rate in the Trajectory Labs test. — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode); [Claude blog](https://claude.com/blog/auto-mode-default-in-claude-code)
- **Official guidance on bypass:**
  - "Only use this mode in isolated environments like containers or VMs where Claude Code can't cause damage." — [Permissions docs](https://code.claude.com/docs/en/permissions)
  - Use it in "isolated containers, VMs, or dev containers without internet access". — [Permission modes](https://code.claude.com/docs/en/permission-modes)
  - It refuses root/sudo outside a recognized sandbox. Admins can disable it via managed `disableBypassPermissionsMode`. — [Permission modes](https://code.claude.com/docs/en/permission-modes)
- **Hardening after the fact (CHANGELOG):**
  - "Fixed .git, .claude, and other protected directories being writable without a prompt in bypassPermissions mode"
  - "Fixed compound Bash commands bypassing forced permission prompts for safety checks and explicit ask rules in auto and bypass-permissions modes"
  - "Security: sandbox auto-allow no longer bypasses the dangerous-path safety check for rm/rmdir targeting /, $HOME"
  - "Fixed a Bash tool permission bypass where a backslash-escaped flag could be auto-allowed as read-only"
  - "Fixed permission bypass via shell line continuation"
  - "Fixed security vulnerability where Bash tool permission checks could be bypassed using prefix matching"
  - "Bash deny rules now match commands wrapped in env/sudo/watch/…" (v2.1.113)
  - — [CHANGELOG](https://github.com/anthropics/claude-code/blob/main/CHANGELOG.md)
- **Prompt injection posture:** layered defenses.
  - the input-side probe
  - the reasoning-blind classifier
  - sandbox network isolation, which holds "even if a prompt injection bypasses Claude's decision-making"
  - workspace trust gating repo-supplied allow rules
  - — [Anthropic Engineering](https://www.anthropic.com/engineering/claude-code-auto-mode); [Permissions docs](https://code.claude.com/docs/en/permissions)

### Inferences
- **Many of the bypass-class bugs are parser escapes:** prefix matching, line continuation, backslash escapes, compound commands. This is strong evidence that string-matching shell commands is inherently leaky. Anthropic responded by layering an OS sandbox and a semantic classifier rather than by perfecting the parser.
- **Behavioral data shaped the product direction.** Users flock to bypass or broad allow rules (25% bypass starts; 49.5% have Bash allow rules), so Anthropic chose to make a *safer autonomous default* (auto) rather than try to make users read prompts.

### Gaps
- I couldn't verify primary sources for the Oct 2025 Wolak incident (GitHub #10077) or the Tom's Hardware case; their details are from search summaries only.
- I found no Anthropic post-mortem on any specific public user data-loss incident.
