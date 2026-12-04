import { Analogy, Code, Figure, PostSection, type Post } from "../components/Blog"
import type { Chapter } from "../components/Reading"
import { CrashSteps, DiffRestore, FileTree, RedoPanels, ShadowGit, SnapshotRecords, SnapshotTimeline, ThreeLanes } from "../figures/persistence"

const CHAPTERS: Chapter[] = [
  { id: "p-problem", title: "只撤销对话，为什么不够" },
  { id: "p-idea", title: "思路：一本日记，两种存档" },
  { id: "p-journal", title: "日记：只往后写的会话文件" },
  { id: "p-undo", title: "撤销和重做，都只是再写一行" },
  { id: "p-kernel", title: "存档一：Python 变量" },
  { id: "p-files", title: "存档二：工作区文件" },
  { id: "p-crash", title: "撤销到一半，进程没了" },
  { id: "p-cost", title: "我们放弃了什么" },
]

function Body() {
  const ch = (i: number) => CHAPTERS[i]!
  return (
    <>
      <PostSection chapter={ch(0)} index={0}>
        <p>
          大多数聊天工具的“撤销”，就是删掉最后几条消息。对一个只会说话的模型，这就够了。
        </p>
        <p>
          pylon 的模型不只是说话。它唯一的工具是 <code>python_repl</code>：在一个一直开着的 Python 进程里写代码、跑代码。代码会读文件、改文件、把中间结果存进变量。所以一轮对话结束后，变了的不只是聊天记录，而是三样东西：
        </p>
        <ul className="bullets">
          <li>
            <strong>对话</strong>：你说了什么，模型回了什么；
          </li>
          <li>
            <strong>Python 变量</strong>：比如模型搜出来的 <code>hits</code>、算好的 <code>path</code>；
          </li>
          <li>
            <strong>工作区文件</strong>：比如被改掉的 <code>loop.zig</code>、新建的 <code>out.txt</code>。
          </li>
        </ul>
        <Figure
          n={1}
          width={720}
          height={300}
          label="三条时间线：对话、Python 变量、工作区文件，随着每一轮一起变化；撤销第 2 轮时三条线一起回到第 2 轮开始之前"
          caption="三样状态随每一轮一起变化。撤销第 2 轮，三条线要一起回到虚线那里。"
        >
          <ThreeLanes />
        </Figure>
        <p>
          如果只撤销对话，会出现一种很糟糕的状态：模型以为自己还没改 <code>loop.zig</code>，但磁盘上已经改了；它以为 <code>hits</code>{" "}
          还没算，但内核里还留着。模型的认知和真实世界对不上，接下来每一步都可能建立在错误的前提上。
        </p>
        <p>所以 pylon 的撤销要做到：<strong>三样东西一起回去，做不到的部分要明说</strong>。</p>
      </PostSection>

      <PostSection chapter={ch(1)} index={1}>
        <p>最直觉的做法是“录像回放”：把每一步记下来，撤销时从头重放到某个位置。这条路走不通，原因有两个：</p>
        <ul className="bullets">
          <li>模型的输出不是确定的，同样的输入再跑一次，写出的代码可能不一样；</li>
          <li>
            代码有副作用。<code>sh.run("rm build/")</code> 重放两次，就是删两次。
          </li>
        </ul>
        <p>所以 pylon 把“记录”和“恢复”拆开了：</p>
        <Analogy>
          <p>
            想象一个玩游戏的人。他有一本<strong>日记</strong>，每做一件事就在末尾记一行，从不涂改。他还会在每一关开始前<strong>存档</strong>
            。想回到第 2 关开头，他不会把前面的操作重新玩一遍，而是直接读第 2 关的存档，再在日记里写一行“我读档回到了第 2 关开头”。
          </p>
        </Analogy>
        <p>
          pylon 里，日记就是<strong>会话文件</strong>，负责记录“发生了什么”。存档有两种：<strong>内核快照</strong>存 Python 变量，
          <strong>shadow git</strong> 存工作区文件，负责记录“能回到哪里”。下面一个个看。
        </p>
      </PostSection>

      <PostSection chapter={ch(2)} index={2}>
        <p>
          每个会话对应一个文本文件：<code>~/.pylon/sessions/&lt;id&gt;.jsonl</code>。一行一条记录（entry），只在末尾追加，已经写下的字节永远不改。
        </p>
        <p>
          每条记录都有自己的 <code>id</code>，以及一个 <code>parent_id</code> 指向“上一条”。平时 parent 就是前一行，所以看起来像一个列表。撤销的时候，新写的那一行会把
          parent 指向更早的某一行，列表就分了叉，变成一棵树。
        </p>
        <Figure
          n={2}
          width={720}
          height={330}
          label="左边是会话文件的六行，右边是按 parent_id 连起来的树；第 5 行 undo 挂在第 2 行下面，第 3、4 行成为旧分支"
          caption="左边是文件里真实的行，右边是按 parent_id 读出来的树。第 5 行是一次撤销：它挂在第 2 行下面，于是第 3、4 行成了旁支。"
        >
          <FileTree />
        </Figure>
        <p>
          规则只有一条：<strong>文件的最后一行就是“当前位置”</strong>，叫 leaf。要知道当前的对话是什么，就从 leaf 顺着 parent 一路往上走到根，路上经过的记录就是当前这条线。旁支上的记录还在文件里，只是不在这条线上了。
        </p>
        <p>记录分好几种，最常见的是：</p>
        <ul className="bullets">
          <li>
            <code>item</code>：要发给模型的一条消息；
          </li>
          <li>
            <code>event</code>：界面上要显示的一个事件，比如一段输出、一次审批；
          </li>
          <li>
            <code>turn</code>：标记“新的一轮从这里开始”，同时记下这一刻的两个存档在哪；
          </li>
          <li>
            <code>undo</code> / <code>redo</code> / <code>compaction</code>：撤销、重做、压缩上下文。
          </li>
        </ul>
        <p>
          界面和模型上下文写在同一个文件里，所以移动一次 leaf，两边就一起回去了，不需要同步两份数据。
        </p>
        <p>
          这个文件还有个好处：它就是普通文本。想知道某个会话发生过什么，直接 <code>grep</code>。写入也很便宜：每条记录一次{" "}
          <code>write</code>，不做 fsync。daemon 崩了，最多丢正在写的那一行；下次打开时如果最后一行只写了一半，就把它截掉。这是整个系统里唯一会改动会话文件已有内容的地方。
        </p>
      </PostSection>

      <PostSection chapter={ch(3)} index={3}>
        <p>
          撤销 = 在文件末尾写一行 <code>undo</code>，把它的 parent 指向目标那一轮开始之前。这一行同时记下“我是从哪个位置撤回来的”（
          <code>from_leaf</code>）。
        </p>
        <p>
          重做不需要单独的“重做栈”。从 leaf 往上看：如果碰到一行 <code>undo</code>，说明刚撤销过，可以按它记的 <code>from_leaf</code>{" "}
          回去；如果碰到的是别的（比如你在撤销后又发了一条新消息），就不能重做了。这和文本编辑器的行为一样。
        </p>
        <Figure
          n={3}
          width={720}
          height={300}
          label="三个小树：撤销之后 U 是 leaf 并记着 L；重做时在 L 下面挂一个 R；撤销后发新消息时 T3 挂在 U 下面，从而无法重做"
          caption="同一棵树的三个时刻。P 是第 2 轮开始之前，T2 是第 2 轮，L 是撤销前的位置。橙色的点是当前 leaf。"
        >
          <RedoPanels />
        </Figure>
        <p>
          还有一个顺带得到的好处：<strong>压缩上下文也只是写一行</strong> <code>compaction</code>
          ，里面是之前对话的摘要。拼上下文时遇到它，就把前面的内容换成摘要。如果之后撤销到了压缩之前，那一行就不在当前这条线上了，模型自然拿回完整的原始对话，不需要专门写代码。
        </p>
      </PostSection>

      <PostSection chapter={ch(4)} index={4}>
        <p>
          Python 变量存在内核进程的内存里。进程崩了、daemon 重启了，内存就没了。所以每一轮结束后，pylon 会把变量存成一份快照：
          <code>kernel-state.dill</code>。
        </p>
        <p>
          这里用的是 <code>dill</code>，一个比标准 pickle 能存更多东西的序列化库。关键在于：<strong>一个变量一条记录</strong>
          ，不是把所有变量打成一个包。
        </p>
        <Figure
          n={4}
          width={720}
          height={270}
          label="快照文件由一个 PYLONKS1 头和每个变量一条记录组成；cfg 和 df 写进快照，sock 序列化失败被跳过，_tmp 和 SDK 对象不参与"
          caption="快照文件的格式：一个固定的头，后面每个变量一条“长度 + 名字 + 长度 + 内容”的记录。sock 存不了，只跳过它自己。"
        >
          <SnapshotRecords />
        </Figure>
        <p>
          为什么要拆开存？因为总有存不了的东西：网络连接、线程、某个库的句柄。如果打成一个包，一个坏变量会让整份快照失败。拆开之后，失败的只是它自己，名字和原因记在旁边的清单{" "}
          <code>kernel-state.json</code> 里。下次恢复时，模型会被明确告知：“恢复了 cfg、df；sock 没能恢复，原因是……”。
        </p>
        <p>快照什么时候拍？</p>
        <Figure
          n={5}
          width={720}
          height={285}
          label="时间线：第 1 轮结束时后台拍快照 A，第 2 轮开始时把当前快照硬链接成 kernel/2，第 2 轮结束拍快照 B；kernel/2 仍指向 A，kernel-state 指向 B"
          caption="每轮结束在后台拍一次；每轮开始时用硬链接把当前快照“冻结”成 kernel/<这一轮的 id>，撤销时用的就是它。"
        >
          <SnapshotTimeline />
        </Figure>
        <ul className="bullets">
          <li>
            <strong>每轮结束</strong>，并且这一轮真的跑过 Python：在后台拍，不耽误你看结果；
          </li>
          <li>
            <strong>每轮开始</strong>：把当前的 <code>kernel-state</code> 硬链接一份，叫 <code>kernel/&lt;这一轮的 id&gt;</code>
            。硬链接不复制数据，只是给同一份内容再起一个名字。之后写新快照时是“写一个新文件再换名”，旧的那份内容不受影响，所以这个名字就一直指着那一刻的快照；
          </li>
          <li>
            <strong>daemon 正常退出前</strong>：补拍一次，最多等 10 秒。
          </li>
        </ul>
        <p>
          恢复时还有个坑：dill 恢复“打开的文件”时，会按当时的模式重新打开它。如果当时是写模式 <code>"w"</code>
          ，重新打开就会把你的文件清空。所以恢复时把文件对象换成一个占位符，不真的去打开。
        </p>
        <p>没装 dill 的话，快照功能关闭，提示一次。pylon 照常能用，只是变量不能跨重启保留。</p>
      </PostSection>

      <PostSection chapter={ch(5)} index={5}>
        <p>
          文件的存档用 git，但<strong>不是你的 git</strong>。pylon 给每个工作区单独建一个仓库，放在{" "}
          <code>~/.pylon/shadow/</code> 下，你在项目目录里看不到它。你的 <code>.git</code>、分支、暂存区、hooks，一样都不碰。
        </p>
        <Figure
          n={6}
          width={720}
          height={290}
          label="左边是用户的 .git，pylon 不读也不写；中间是工作区文件；右边是 ~/.pylon 里的 shadow 仓库，工作区文件的快照写进这里，每个快照一个独立的 commit 和 ref"
          caption="shadow 仓库在工作区外面，只借用 git 存文件内容的能力。"
        >
          <ShadowGit />
        </Figure>
        <p>
          每一轮开始前，pylon 把工作区当前的样子拍进 shadow 仓库，得到一个 commit，记在这一轮的 <code>turn</code>{" "}
          记录里。你的 <code>.gitignore</code> 照常生效，所以 <code>node_modules</code> 这类东西不会被存进去。
        </p>
        <p>
          一个细节：这些 commit 之间<strong>没有父子关系</strong>。普通 git 历史是一条链，只要最新的还在，整条链就都删不掉。这里每个快照独立挂一个名字（ref），旧到不需要了就把名字删掉，git
          的垃圾回收就能真正把空间收回来。
        </p>
        <p>撤销时，也不是把整个工作区换回去，而是先比较两个快照，只动有差异的文件：</p>
        <Figure
          n={7}
          width={720}
          height={262}
          label="四个文件的对比表：loop.zig 改回 40，out.txt 删掉，README.md 和 notes.md 两个快照里一样所以不碰"
          caption="撤销第 2 轮：比较“第 2 轮开始前”和“现在”的快照，只有有差异的文件会被改回或删掉。"
        >
          <DiffRestore />
        </Figure>
        <p>
          注意 <code>notes.md</code>：它是你在第 2 轮开始<strong>之前</strong>手动改的，两个快照里都有这份改动，所以撤销不会抹掉它。反过来，如果第 2
          轮进行期间有别人改了文件，比如同一个工作区里的另一个会话，那个改动也会被一起撤回。shadow git 只看得到文件内容，分不清是谁改的。
        </p>
        <p>有些情况这套机制覆盖不到，pylon 会如实告诉你，而不是假装成功：</p>
        <ul className="bullets">
          <li>没装 git：文件不恢复，对话和变量照常撤销；</li>
          <li>工作区太大（第一次快照前统计，超过 2 万个文件或 1GB）：对这个工作区关闭文件快照，提示你补 .gitignore；</li>
          <li>超过 50MB 的单个文件、被 .gitignore 忽略的文件：不跟踪；</li>
          <li>工作区外面的文件、网络请求、git push：撤不回，只在撤销结果里列出来。</li>
        </ul>
      </PostSection>

      <PostSection chapter={ch(6)} index={6}>
        <p>
          撤销要跑 git、要重启内核，可能要好几秒。这期间你按了 Ctrl+C、或者 daemon 被杀了，都是很正常的事。所以撤销被拆成了五步，中间夹着一个“意图文件”{" "}
          <code>pending.json</code>：
        </p>
        <Figure
          n={8}
          width={720}
          height={262}
          label="撤销的五个步骤：保存现场、写 pending.json、追加 undo 行、恢复文件和内核、删除 pending.json；在第三步之前或之后崩溃，分别有不同的处理"
          caption="第 ③ 步是分界线：写下 undo 那一行，这次撤销就算“提交”了。"
        >
          <CrashSteps />
        </Figure>
        <p>下次打开会话时，如果 <code>pending.json</code> 还在，就看文件的最后一行：</p>
        <ul className="bullets">
          <li>不是那行 undo：说明崩在提交之前，什么都没发生，删掉意图文件即可；</li>
          <li>就是那行 undo：说明已经提交、但文件和内核还没恢复完，那就再恢复一遍。</li>
        </ul>
        <p>
          “再恢复一遍”是安全的，因为恢复是幂等的：文件按目标快照覆盖，内核快照整份替换，做一遍和做三遍结果一样。
        </p>
        <Code>{`~/.pylon/session-artifacts/<session_id>/
├── kernel-state.dill · .json      # 最新的变量快照
├── kernel/<这一轮的 id>.dill · .json     # 每轮开始时冻结的快照
└── pending.json                   # 只在撤销 / 重做进行中存在`}</Code>
      </PostSection>

      <PostSection chapter={ch(7)} index={7}>
        <p>每个设计都有代价。下面这些是我们清楚、并且选择接受的：</p>
        <ul className="bullets">
          <li>
            <strong>会话文件只增不减。</strong>撤销掉的分支永远留在文件里。经常撤销的长会话，文件会越来越大。本地单用户场景下先接受，真的太大了再做“把当前这条线导出成新会话”。
          </li>
          <li>
            <strong>不 fsync。</strong>断电可能丢掉最近几行。这是本地开发工具，我们用一点可靠性换写入速度。
          </li>
          <li>
            <strong>变量之间的共享关系会丢。</strong>
            <code>b = a</code> 恢复以后是两个独立的对象。这是“一个变量一条记录”的直接代价。
          </li>
          <li>
            <strong>内核快照只留最近 20 轮。</strong>每轮一份完整快照，没有去重。撤销到更早的轮次时，对话和文件照常回去，变量从空开始，并且会明确告诉模型。
          </li>
          <li>
            <strong>撤销后、重做前手改的文件，重做时会被覆盖</strong>（只限于那次撤销涉及的文件）。
          </li>
          <li>
            <strong>外部副作用撤不回。</strong>发出去的请求、推上去的代码，只能告知，不能回滚。
          </li>
        </ul>
        <p>
          这些取舍背后是同一个原则：pylon 是一个本地、单用户的工具，我们针对真实会发生的情况做设计，比如进程被杀、没装 dill、工作区太大；而不是为几乎不会发生的情况堆防御，比如本地日志文件中间坏掉一行。遇到真实的失败时，如实告诉你和模型，而不是假装成功。
        </p>
      </PostSection>
    </>
  )
}

export const persistencePost: Post = {
  slug: "persistence",
  topic: "持久化",
  title: "撤销键背后：把对话、变量和文件一起倒回去",
  summary:
    "pylon 的撤销不只是删几条消息。这篇用一本日记和两种存档的比喻，讲清楚会话文件、内核快照和 shadow git 是怎么配合的，以及我们为此放弃了什么。",
  minutes: 15,
  figures: 8,
  chapters: CHAPTERS,
  tldr: [
    "会话文件是一本只往后写的日记，撤销和重做都只是在末尾再写一行。",
    "Python 变量和工作区文件各有一种存档：按变量的 dill 快照，和一个你看不见的 git 仓库。",
    "撤销就是“读档 + 在日记里记一笔”，从不靠重放代码；做不到的部分会如实告诉你和模型。",
  ],
  Body,
}
