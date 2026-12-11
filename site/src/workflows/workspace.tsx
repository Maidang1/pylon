import { Arrows, Code as Example, Figure } from "../components/Blog"
import type { Workflow } from "./types"
import { Box } from "../figures/workflows"

export const workspace: Workflow = {
  slug: "workspace",
  title: "为仓库配置规则、技能和审查流程",
  summary: "在 AGENTS.md 写下项目约定，把常用提示和技能放入 .pylon。用 /diff 查看当前工作区的 Git 差异，再用 /review 让模型审查改动。",
  sections: [
    { title: "追踪一条指令从哪里来", body: <>
      <p>daemon 先读个人目录，再读工作区。每层按 AGENTS.override.md、AGENTS.md、CLAUDE.md、.claude/CLAUDE.md 的顺序选第一份非空文件。规则目录递归读取；带 paths 选择器的 Claude 规则先列出适用路径，模型可按需读取正文。模型在子目录工作时可用 <code>harness.instructions_for("packages/ui")</code> 获取沿途指令。</p>
      <p><code>/system-prompt</code> 展示实际组装的指令。<code>/compact 保留复现步骤</code> 会把指定重点交给摘要请求，Python 变量继续留在内核里。</p>
    </> },
    { title: "打开 packages/ui 时，模型究竟读到哪几份 Markdown", body: <>
      <p>假设个人目录有 AGENTS.md，仓库里也有一份，另外团队把 React 约定写在 .claude/rules/react.md，并在文件头声明 paths。每次组装系统指令，<code>context.write</code> 创建 Loader，依次执行下面三次调用。它们共用 remaining，初始为 128 × 1024 字节。</p>
      <Example>{`try ctx.instructions(home);
try ctx.rules(home, "rules");
try ctx.project(workspace);`}</Example>
      <p><code>Loader.project</code> 先找该层的指令文件，再依次扫描 .pylon/rules 和 .claude/rules。各规则目录递归收集 Markdown 路径，排序后逐一处理。普通规则会扣除实际内容的字节数并写入提示；带 paths 的规则只写入路径和选择器所在的文件头，提示模型在处理匹配文件时用 fs.read 读取正文。超出剩余预算的文件会在 diagnostics 里留下路径和原因。</p>
      <Figure n={1} width={720} height={226} label="根提示与按需读取子目录是两次独立的加载" caption="进入 packages/ui 后，forDirectory 单独返回 packages 到 ui 的规则。个人和仓库根的内容已经在系统提示中；同级的 packages/api 也不在这条路径上。">
        <Arrows id="rules-order" />
        <text x="18" y="23" className="d-label-muted">组装根会话的 system prompt</text>
        <Box x={18} y={36} width={186} name="个人指令" detail="home 下的一份指令" />
        <Box x={260} y={36} width={186} name="个人规则" detail="home/rules/" />
        <Box x={502} y={36} width={196} name="仓库根" detail="本层指令与两处规则目录" />
        <path d="M204 67 H257 M446 67 H499" className="d-line" markerEnd="url(#rules-order-ink)" />
        <text x="18" y="133" className="d-label-muted">harness.instructions_for("packages/ui")</text>
        <Box x={18} y={146} width={186} name="packages" detail="先追加外层约定" />
        <Box x={260} y={146} width={186} name="packages/ui" detail="最后追加最近一层" active />
        <path d="M204 177 H257" className="d-line" markerEnd="url(#rules-order-ink)" />
      </Figure>
      <p><code>forDirectory</code> 先解析真实路径并要求目标是工作区内的目录，从 ui 向上收集父目录，到仓库根就停。写出时反向遍历，所以调用者收到的是由外向内的文本。内置测试创建 lib/ui 和同级 other，逐项检查外层规则排在内层之前、根指令没有重复、兄弟目录没有混入。这也解释了为什么单看根目录的 /system-prompt 找不到所有子项目的规则。</p>
    </> },
    { title: "复用团队的命令和工具", body: <>
      <p>将 Markdown 模板放到 <code>.pylon/prompts/</code>，文件名就是斜杠命令。模板支持 <code>$1</code>、<code>$@</code> 和参数切片。也可以发现 Claude 命令和 .agents/skills 下的技能。<code>/skills</code> 展示生效和被覆盖的条目。内置 <code>/skill-creator</code> 帮助编写技能，<code>/review-evidence</code> 引导审查时记录证据。</p>
      <Example>{`pylon-agent package install ./team-tools --local
pylon-agent package list --local
pylon-agent mcp list`}</Example>
      <p>package 从本地路径安装技能和模板。默认作用于个人目录，--local 写到当前项目的 .pylon，两个范围独立更新和卸载。个人 Pylon 技能的 run.py 可用 <code>skills.run</code> 调用，沿用 sh.run 的权限检查。MCP 的 add、get、list、remove 管理用户配置，支持 stdio 子进程及 HTTP 服务。<code>/mcp</code> 可查看工具和处理项目信任。</p>
    </> },
    { title: "安装包之后改过一个模板，更新会覆盖它吗", body: <>
      <p>执行 <code>package install ./kit --local</code> 时，<code>changePackage</code> 先在临时目录制作资源快照，写下 receipt.json，记录来源、资源路径和项目安装时各资源的内容哈希。正式安装目录接收快照，.pylon/prompts 和 .pylon/skills 下的公开入口是指向这份快照的相对符号链接。整个项目移到另一目录，链接仍能解析。</p>
      <Figure n={2} width={720} height={223} label="项目包的源文件、安装快照、公开符号链接与安装收据" caption="运行时沿实线读取已安装的快照。修改源目录要执行 update 才能更新快照；直接编辑公开入口会改变快照内容，下一次更新会察觉它与 receipt 中的哈希不同。">
        <Box x={14} y={32} width={190} name="kit/prompts/" detail="模板源文件" />
        <Box x={260} y={32} width={196} name="安装目录" detail="复制出的模板内容" active />
        <Box x={512} y={32} width={194} name=".pylon/prompts/" detail="指向安装目录的相对链接" />
        <path d="M204 63 H258 M512 63 H459" className="d-line" />
        <text x="231" y="53" textAnchor="middle" className="d-label">复制</text>
        <text x="484" y="53" textAnchor="middle" className="d-label">读取</text>
        <path d="M358 94 V138" className="d-line-muted d-dash" />
        <Box x={224} y={140} width={268} name="receipt.json" detail="source · resources · hashes" />
      </Figure>
      <p>更新前，代码逐项比较 linkState 和 receipt。若入口仍指向安装快照、但目标内容的哈希变了，说明有人通过这个链接编辑过文件。更新会指出冲突。此时卸载，代码会删除链接，把备份中那份编辑过的文件搬到原入口位置。结果是同一路径下留下普通文件，用户写的内容保留。测试还覆盖了在技能目录里另加 notes.md 的情况。</p>
      <p>写磁盘时，函数暂留旧快照，将新目录 rename 到正式位置，再调整每个公开链接。每次改动成功就登记反向操作；若中途出错则按逆序恢复。项目资源只有在内容和归属都与收据吻合时才允许覆盖。</p>
      <p>安装完成后，<code>skills.discover</code> 才负责让模型和斜杠命令发现资源。<code>Catalog.add</code> 用名字查 winners，先找到的有效定义占位，后来的记录带 shadowed_by，因此面板能解释为什么同名模板没有生效。只有个人 Pylon 技能才会补上 entrypoint。Python 侧的 <code>SkillsSDK.run</code> 读取这个路径，用 shlex.join 组装解释器、-I、-B、run.py 以及逐个参数，再通过 ShSDK 进入常规 shell 权限流程。</p>
    </> },
    { title: "MCP 配置写入哪一层", body: <>
      <p><code>manageMcp</code> 打开 PYLON_HOME 下的 config.json，在管理锁内只更新 mcpServers 对象中的指定名称，保留同一文件里的 provider 等配置。stdio 入口在双短横线处分开命令和选项，数组第一项写 command，其余原样写 args；带空格的参数仍是一个数组元素。</p>
      <p>HTTP 入口写入 url 与 headers。用 <code>--bearer-token-env-var</code> 时保存的是对环境变量的引用；get 展示手工写入的字面 header 或 env 值时会遮盖它们。list、get 读的是用户配置；连接后的工具发现、项目信任与审批状态则由 daemon 管理，可以在 /mcp 面板查看。</p>
    </> },
    { title: "审查 Git 变更，回滚已批准的规则", body: <>
      <p><code>/diff</code> 收集已暂存、未暂存以及未被 Git 忽略的新文件内容。<code>/review 检查导出兼容性</code> 把实际补丁与关注点交给一次禁用工具的模型请求。脚本也可以运行 <code>pylon-agent review</code>。</p>
      <p><code>/refine</code> 可提议修改技能、记忆、提示模板和子 Agent 定义。批准后，daemon 按会话记录目标文件和前后内容。<code>/refine history</code> 列出修订，<code>/refine rollback ID</code> 核对当前内容仍与批准后相同，再恢复旧版本或删除当时新建的文件。之后手动改过的文件会报告冲突。</p>
    </> },
    { title: "从未跟踪文件到审查结果，再看一次规则回滚", body: <>
      <p>设仓库里同时有已暂存的代码、暂存后继续改的同一文件，以及新写的测试。<code>workspaceDiff</code> 分开读取 cached diff 和普通 diff，再用 <code>git ls-files --others --exclude-standard -z</code> 取得新文件名。对每个新文件，代码用 /dev/null 作旧内容运行 git diff --no-index。这个命令发现差异会退出 1，调用方保留 stdout 作为补丁。因而模型能审查新测试的实际内容。</p>
      <p>TUI 等补丁收集结束后再次核对当前附加的会话，才把关注点和补丁发给 <code>review.run</code>。<code>reviewThread</code> 把输入作为单条请求交给无工具的模型调用。这里模型能看到的证据就是调用方收集的文本，补丁中未包含的上下文需要读者另行核实。</p>
      <p>若审查后用 /refine 把经验写成一条规则，<code>revisions.apply</code> 会为该次批准生成 ID，在会话 artifacts 的 refinements 目录记录 target、before、after，再应用提案。应用失败会清理刚写的记录。下面是 rollback 比较目标文件的关键两行。</p>
      <Example>{`const current = try harness.readPrior(a, s.rt.io, rev.target);
if (!std.mem.eql(u8, current orelse return error.TargetChanged, rev.after)) return error.TargetChanged;`}</Example>
      <p>例如批准时将 A 改为 B，后来用户把文件改成 C。目标内容与 after 不同，返回 TargetChanged，C 仍在。若内容仍是 B，而且 before 保存了 A，就原子写回 A；若 before 为空，说明当时新建了文件，回滚会删除它。最后记录 restored，历史面板可以据此显示修订已恢复。</p>
    </> },
  ],
  files: ["src/client/manage-package.ts", "src/client/manage-mcp.ts", "zig/engine/extensibility/harness/context.zig", "zig/engine/extensibility/harness/skills.zig", "zig/engine/extensibility/harness/revisions.zig", "src/client/workspace-tools.ts", "tests/manage-cli.test.ts"],
}
