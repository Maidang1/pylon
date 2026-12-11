import { ChapterSection, Code, Guest, Host, Insert, type Chapter, type Episode } from "../components/Podcast"

const CHAPTERS: Chapter[] = [
  { id: "c-three", title: "倒带要倒哪三样东西" },
  { id: "c-replay", title: "一条原则：不靠重放" },
  { id: "c-tree", title: "会话文件：一棵只追加的树" },
  { id: "c-disk", title: "写盘与崩溃：只修最后一行" },
  { id: "c-context", title: "上下文、压缩和元数据" },
  { id: "c-kernel", title: "Python 变量：按变量拍快照" },
  { id: "c-git", title: "工作区文件：一个你看不见的 git" },
  { id: "c-undo", title: "撤销与重做：只追加一条 entry" },
  { id: "c-pending", title: "撤销到一半崩了：pending.json" },
  { id: "c-tradeoffs", title: "取舍清单，和还没想清楚的事" },
]

const TRADEOFFS: [string, string, string][] = [
  ["树形、只追加的 JSONL", "撤销、重做、压缩都只是追加一行；崩溃最多丢一行", "被放弃的分支永不删除，文件只增不减"],
  ["每条 entry 一次 write，不 fsync", "写入便宜，不拖慢 turn", "断电时可能丢掉最近几行"],
  ["UI 事件和模型上下文放在同一个文件", "一条时间线，撤销只移动一次 leaf", "文件更大，attach 时要再顺序读一遍"],
  ["不做字节偏移缓存", "加载逻辑就是一次流式读", "超长会话的加载时间随文件线性增长"],
  ["按变量用 dill 序列化", "一个坏变量只跳过它自己", "变量间的共享引用丢失；快照之间不去重"],
  ["用硬链接冻结每轮开始时的快照", "不复制数据", "只保留最近 20 轮，更早的撤销内核从空开始"],
  ["独立 shadow git，commit 不带父节点", "永远不碰你的 .git；删 ref 后 gc 能真正回收", "首次快照有规模上限；被忽略的文件不跟踪"],
  ["只恢复两个快照之间变化的路径", "没变过的文件一个都不碰", "这段时间里别的会话改的文件也会被拨回；撤销后手改的文件，重做时会被覆盖"],
  ["永远不靠重放代码恢复", "结果确定，副作用不会执行两次", "外部副作用撤不回，只能如实告知"],
]

function Transcript() {
  const ch = (i: number) => CHAPTERS[i]!
  return (
    <>
      <ChapterSection chapter={ch(0)} index={0}>
        <Host>
          <p>
            欢迎收听 pylon 技术播客第一期，今天聊持久化。很多 agent 的持久化就是把聊天记录存成一个 JSON。pylon
            为什么专门写了一份四百多行的设计文档？
          </p>
        </Host>
        <Guest>
          <p>
            因为 pylon 的状态不只是聊天记录。模型只有一个工具 <code>python_repl</code>，它在一个常驻的 Python
            内核里写代码。所以一轮结束之后，有三样东西变了：对话本身、内核里的变量、工作区里的文件。
          </p>
        </Guest>
        <Host>
          <p>所以撤销的时候，三样都要回去。</p>
        </Host>
        <Guest>
          <p>
            对。假设只回退对话：模型以为它还没改 <code>loop.zig</code>，磁盘上其实已经改了；它以为变量{" "}
            <code>hits</code> 还没算，内核里其实还在。模型的认知和世界对不上，接下来每一步都可能出错。设计文档里专门有一条不变量，叫“模型的信念与世界一致”。
          </p>
        </Guest>
        <Host>
          <p>那做不到的时候呢？比如用户机器上没有 git。</p>
        </Host>
        <Guest>
          <p>
            那就如实说。撤销照样回退对话和内核，然后在结果和给模型的说明里写清楚“文件没有恢复”。宁可报告降级，也不假装成功。
          </p>
        </Guest>
        <Insert title="三样状态，各自的真相源">
          <div className="table-scroll">
            <table className="data">
              <thead>
                <tr>
                  <th>状态</th>
                  <th>真相源</th>
                  <th>撤销时</th>
                </tr>
              </thead>
              <tbody>
                <tr>
                  <td>模型上下文、UI 时间线</td>
                  <td>会话文件里当前路径上的 entry</td>
                  <td>移动 leaf</td>
                </tr>
                <tr>
                  <td>Python 变量</td>
                  <td>内核进程内存；dill 快照</td>
                  <td>用目标 turn 开始时的快照重启内核</td>
                </tr>
                <tr>
                  <td>工作区文件</td>
                  <td>磁盘；shadow git commit</td>
                  <td>按 diff 恢复</td>
                </tr>
                <tr>
                  <td>标题、token 用量</td>
                  <td>会话文件里的 session_info / usage</td>
                  <td>不变，花掉的 token 不会退回</td>
                </tr>
              </tbody>
            </table>
          </div>
        </Insert>
      </ChapterSection>

      <ChapterSection chapter={ch(1)} index={1}>
        <Host>
          <p>说到回退，最直觉的做法是把每一步记下来，需要的时候从头重放到某一步。</p>
        </Host>
        <Guest>
          <p>
            这条路一开始就排除了。LLM 的输出不确定，重放一次得到的不是同一段代码；工具又有副作用，
            <code>sh.run("rm …")</code> 重放两次就是删两次。
          </p>
          <p>
            所以 pylon 的原则只有一句：<strong>日志负责“发生了什么”，快照负责“能回到哪里”。</strong>
          </p>
        </Guest>
        <Host>
          <p>日志只读，不重放。</p>
        </Host>
        <Guest>
          <p>
            对。日志用来拼模型上下文、重放 UI 时间线、找到“那一轮开始之前”在哪。真正把世界拨回去靠两种快照：内核快照和文件快照。后面几章就按这个顺序讲：先讲日志，再讲两种快照，最后讲撤销怎么把它们串起来。
          </p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(2)} index={2}>
        <Host>
          <p>先说日志。它长什么样？</p>
        </Host>
        <Guest>
          <p>
            每个会话一个 JSONL 文件：<code>~/.pylon/sessions/&lt;id&gt;.jsonl</code>。第一行是 header，之后每行一条
            entry。每条 entry 都有 <code>id</code> 和 <code>parent_id</code>，所以它其实是一棵树。
          </p>
        </Guest>
        <Host>
          <p>为什么要是树？一个列表不够吗？</p>
        </Host>
        <Guest>
          <p>
            因为撤销。当前位置叫 leaf，规定就是文件的最后一条 entry，新 entry 总挂在 leaf 下面。撤销时什么都不删，只追加一条{" "}
            <code>undo</code> entry，它的 <code>parent_id</code> 指向目标那一轮之前的节点。leaf 就这样“跳”回去了，原来那条分支原样留在文件里。
          </p>
        </Guest>
        <Insert title="会话文件节选：一轮开始，然后被撤销">
          <Code>{`{"type":"session","id":"sess-19a7c3e2b10","workspace":"/Users/me/proj","parent_id":null,"rlm_depth":0,…}
{"type":"turn","id":41,"parent_id":40,"op":"prompt","label":"把失败记录导出到 gen/out.txt","files":"3f2a9c…","kernel":true}
{"type":"event","id":42,"parent_id":41,"event":"user.message","payload":{"text":"把失败记录导出到 gen/out.txt"}}
{"type":"item","id":43,"parent_id":42,"item":{"type":"message","role":"user","content":[…]}}
…
{"type":"undo","id":97,"parent_id":40,"target":41,"from_leaf":96,"files_from":"8b1d07…","restore_files":true,"notice":"…"}`}</Code>
        </Insert>
        <Host>
          <p>这个结构是你们自己设计的吗？</p>
        </Host>
        <Guest>
          <p>
            直接参考了 prime-agent 的会话格式：树形、只追加、leaf 就是最后一行，压缩也是追加一条
            entry。pylon 在它上面补了它没有的两块：每轮开始时的内核快照，和 shadow git 文件快照。有了这两块，撤销才能把变量和文件也带回去。
          </p>
        </Guest>
        <Host>
          <p>entry 一共有几种？</p>
        </Host>
        <Guest>
          <p>
            八种。<code>item</code> 是喂给模型的 Responses API input item；<code>event</code> 是 UI 要重放的帧；
            <code>turn</code> 标记一轮开始；<code>compaction</code>、<code>undo</code>、<code>redo</code>{" "}
            会改变上下文的拼法；<code>session_info</code> 和 <code>usage</code> 是元数据。
          </p>
          <p>UI 事件和模型上下文放在同一个文件里，不分两份。</p>
        </Guest>
        <Host>
          <p>放在一起有什么好处？</p>
        </Host>
        <Guest>
          <p>只有一条时间线。撤销移动一次 leaf，对话和界面就一起回去了，不需要保证两个文件彼此一致。</p>
        </Guest>
        <Host>
          <p>为什么不用 SQLite？</p>
        </Host>
        <Guest>
          <p>
            现在的理由很朴素：一个会话就是一个能 <code>cat</code>、能 <code>grep</code> 的文本文件；追加一行就是一次
            write，崩溃语义很好推理；Zig 那边也不用引入数据库依赖。这个项目的场景是本地、单用户，用不上数据库能提供的大部分东西。
          </p>
        </Guest>
        <Host>
          <p>代价呢？</p>
        </Host>
        <Guest>
          <p>
            被放弃的分支永远不删。经常撤销的长会话，文件会一直变大。目前的判断是这在本地可以接受，先观察实际体积；真的太大了，再做一个“把当前路径导出成新会话”的压实操作。设计文档里把它列成了待验证项。
          </p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(3)} index={3}>
        <Host>
          <p>每写一条 entry 都 fsync 吗？</p>
        </Host>
        <Guest>
          <p>
            不 fsync，每条 entry 就是一次 write。daemon 崩溃最多丢正在写的那一行。断电可能丢得更多，但这是本地开发工具，我们接受这个代价。
          </p>
        </Guest>
        <Host>
          <p>那丢了半行怎么办？</p>
        </Host>
        <Guest>
          <p>
            加载时最后一行不完整、或者不是合法 JSON，就截掉。整个系统里只有这一处会改写会话文件。中间某一行坏了，就跳过并记一条日志，不做更多修复。
          </p>
        </Guest>
        <Host>
          <p>为什么不做更多？</p>
        </Host>
        <Guest>
          <p>
            项目有条工程规则叫“不要过度防御”。一个本地只追加的日志，在文件中间出现坏行，现实里几乎不会发生，为它写恢复路径不划算。
          </p>
          <p>
            同样的理由，加载时也没有字节偏移缓存。流式读一遍文件，内存里只留每条 entry 的 id、parent、类型这些小字段；客户端 attach
            要重放界面时，再顺序读一遍文件，只挑出当前路径上的 event。
          </p>
        </Guest>
        <Host>
          <p>id 是怎么分配的？</p>
        </Host>
        <Guest>
          <p>
            id 就是 seq。daemon 发给客户端的每一帧都有一个递增的 seq，落盘的 entry 直接拿它的 seq 当 id。不落盘的增量帧，比如流式文本的
            delta，也会消耗 seq，所以文件里的 id 不连续，但一定单调递增、永不复用。
          </p>
          <p>父节点总是比子节点先写，所以顺序读文件、只保留路径上的 id，得到的就是有序路径，不用排序。</p>
        </Guest>
        <Host>
          <p>新会话什么时候创建文件？</p>
        </Host>
        <Guest>
          <p>
            惰性创建。会话一开始只在内存里，第一个 turn 开始时才写 header。否则连按几次 <code>/clear</code>
            就会留下一堆空文件。
          </p>
        </Guest>
        <Host>
          <p>两个 daemon 同时写同一个文件呢？</p>
        </Host>
        <Guest>
          <p>
            daemon 启动时会对 <code>~/.pylon/pylond.lock</code> 加 flock，拿不到锁就退出，所以同一个 home 下只有一个写者。这是一个真实存在的场景：用{" "}
            <code>--socket</code> 换一个 socket 路径，就能在同一个 home 下再起一个 daemon。
          </p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(4)} index={4}>
        <Host>
          <p>模型的上下文怎么从这棵树里拼出来？</p>
        </Host>
        <Guest>
          <p>从 leaf 沿 parent_id 一路回到根，得到当前路径，然后从前往后走：</p>
          <ul className="bullets">
            <li>
              <code>item</code>：加进上下文；
            </li>
            <li>
              <code>compaction</code>：把之前收集的全部扔掉，换成一条摘要消息；
            </li>
            <li>
              <code>undo</code> / <code>redo</code>：把它的 notice 作为一条消息加进去，告诉模型刚才发生了什么；
            </li>
            <li>其余类型跳过。</li>
          </ul>
        </Guest>
        <Host>
          <p>压缩也只是追加一条 entry？</p>
        </Host>
        <Guest>
          <p>
            对，压缩不改写文件。这带来一个很划算的副作用：如果一次撤销跨过了压缩点，那条 compaction entry
            就不在新路径上了，模型自然拿回压缩前的完整上下文。这个行为不需要专门写代码。
          </p>
        </Guest>
        <Host>
          <p>标题、token 用量这些元数据存在哪？</p>
        </Host>
        <Guest>
          <p>
            没有单独的元数据文件。标题、首条 prompt、权限模式写成 <code>session_info</code> entry，只写变化的字段，读的时候按文件顺序取每个字段最后一次出现的值。token
            用量是全文件 <code>usage</code> entry 之和。这两样都按文件顺序算，不看路径，所以不随撤销变化。
          </p>
        </Guest>
        <Host>
          <p>那列出会话的时候，要扫一遍所有文件？</p>
        </Host>
        <Guest>
          <p>
            有一个 <code>sessions/index.json</code>，记录所有根会话的标题、工作区、轮数和时间。它是派生数据：daemon
            内存里有一份，会话一有变化就整份原子重写；文件丢了或解析失败，就扫描 <code>sessions/*.jsonl</code> 重建。启动时还会对一次账：索引里有、文件已经没了的删掉；有文件、索引里没有的补上。
          </p>
        </Guest>
        <Insert title="~/.pylon 的布局">
          <Code>{`~/.pylon/                                   # 0700，PYLON_HOME 可覆盖
├── pylond.lock                             # flock：同一 home 只有一个 daemon
├── sessions/
│   ├── index.json                          # 根会话索引，可重建
│   └── <session_id>.jsonl                  # 树形、只追加（0600）
├── session-artifacts/<session_id>/
│   ├── kernel-state.dill · .json           # 最新内核快照（revive 用）
│   ├── kernel/<entry_id>.dill · .json      # 每轮开始时 / 撤销前冻结的快照
│   ├── pending.json                        # 进行中的撤销或重做
│   └── rlm/<child_id>.jsonl                # 子 Agent 的会话文件
└── shadow/<ws_hash>.git/                   # 每个工作区一个 bare 仓库
    ├── index-<session_id>
    └── refs/pylon/<session_id>/<entry_id>`}</Code>
        </Insert>
      </ChapterSection>

      <ChapterSection chapter={ch(5)} index={5}>
        <Host>
          <p>下面是我最好奇的部分：Python 变量怎么存？</p>
        </Host>
        <Guest>
          <p>
            用 dill，但不是把整个命名空间 dump 成一个对象，而是按变量分别序列化。格式很简单：一个 magic 头{" "}
            <code>PYLONKS1</code>，后面每个变量一条记录，依次是名字长度、名字、blob 长度、dill blob。
          </p>
        </Guest>
        <Host>
          <p>为什么要按变量拆开？</p>
        </Host>
        <Guest>
          <p>
            因为总有对象序列化不了：socket、线程、某个库的句柄。整体 dump 的话，一个坏变量就让整份快照失败。按变量拆开，失败只跳过它自己，记进清单的{" "}
            <code>skipped</code>，附上原因。
          </p>
        </Guest>
        <Insert title="kernel-state.json：快照清单">
          <Code>{`{
  "saved_names": ["cfg", "df"],
  "skipped": [{ "name": "sock", "reason": "TypeError: cannot pickle 'socket' object" }],
  "bytes": 18432,
  "python_version": "3.12.7",
  "ts_ms": 1764162100000
}`}</Code>
        </Insert>
        <Host>
          <p>有大小限制吗？</p>
        </Host>
        <Guest>
          <p>
            单个变量 16MB，单次快照 256MB。每条记录的头会先计入总量，所以写完的记录永远不会把总量撑过上限。以{" "}
            <code>_</code> 开头的变量，以及 SDK 注入的 <code>sh</code>、<code>edit</code> 这些对象，都不参与快照。
          </p>
        </Guest>
        <Host>
          <p>快照写到一半崩了怎么办？</p>
        </Host>
        <Guest>
          <p>
            payload 和清单各写一个同目录的临时文件，fsync，两个都写完才依次 <code>os.replace</code>。任何一步失败，上一对完整的快照都还在。
          </p>
        </Guest>
        <Host>
          <p>按变量拆开，代价是什么？</p>
        </Host>
        <Guest>
          <p>
            变量之间的共享引用会丢。<code>b = a</code>，恢复以后是两个独立的对象。这是按变量序列化的直接代价，换来的是一个坏变量不会拖累全部。
          </p>
        </Guest>
        <Host>
          <p>什么时候拍快照？</p>
        </Host>
        <Guest>
          <p>三个时机：</p>
          <ol className="numbered">
            <li>
              <strong>turn 结束，且这轮执行过 Python。</strong>内核上有一个 dirty 标记，每次 exec 时置位。这时异步发{" "}
              <code>snapshot_state</code>，不阻塞这一轮结束。Python 的命令队列是串行的，下一次 exec 自然排在快照后面。
            </li>
            <li>
              <strong>内核正常停止前</strong>，比如 daemon 退出。如果 dirty，就同步补拍一次，最多等 10 秒。
            </li>
            <li>
              <strong>turn 开始时</strong>，先等在途的快照完成，再把最新快照硬链接成 <code>kernel/&lt;turn_id&gt;.*</code>。
            </li>
          </ol>
        </Guest>
        <Host>
          <p>为什么用硬链接？</p>
        </Host>
        <Guest>
          <p>
            Python 写新快照用的是 <code>os.replace</code>，旧的 inode 不受影响。所以硬链接等于把这一刻的快照“冻结”下来，不复制任何数据。撤销用的就是这些按轮冻结的快照。
          </p>
          <p>
            不过它们没有跨快照去重：变量没变的轮次也会存一份完整 payload，只有这一轮完全没跑 Python 时，硬链接才真正省空间。所以只保留当前路径上最近
            20 轮的内核快照。撤销到更早的轮次时，对话和文件照常恢复，内核从空开始，并在说明里写明。
          </p>
        </Guest>
        <Host>
          <p>恢复的时候呢？</p>
        </Host>
        <Guest>
          <p>
            内核进程拉起来、收到 <code>ready</code> 之后，先发 <code>restore_state</code>，再执行用户代码。这里有个坑：dill
            恢复文件对象时，会用保存时的 mode 重新打开文件。如果当时是 <code>"w"</code>，等于把用户的文件清空了。所以恢复时用一个{" "}
            <code>GuardedUnpickler</code>，把文件句柄换成占位对象。这个做法也是从 prime-agent 学来的。
          </p>
        </Guest>
        <Host>
          <p>如果恢复本身把内核搞崩了呢？比如反序列化一个大对象时 OOM。</p>
        </Host>
        <Guest>
          <p>
            同一份快照连续失败两次就放弃，以空内核启动并告诉模型。每次 revive 都会往上下文里注入一句话：恢复了哪些变量、哪些没恢复、快照之后执行的代码效果已经丢失。
          </p>
        </Guest>
        <Host>
          <p>dill 反序列化等于执行代码。安全上怎么考虑的？</p>
        </Host>
        <Guest>
          <p>
            快照只在 <code>~/.pylon</code> 里，目录 0700、文件 0600。快照路径只由 daemon 根据校验过的 session id
            拼出来，不接受客户端传入，也不暴露给任何外部 RPC。一个已经能改你 home 下 0600 文件的攻击者，用不着 dill。所以我们没有给快照加签名或校验。
          </p>
        </Guest>
        <Host>
          <p>没装 dill 呢？</p>
        </Host>
        <Guest>
          <p>快照和 revive 都会关闭，并提示一次“安装 dill 以启用”。其他功能照常，只是变量没法跨重启保留。</p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(6)} index={6}>
        <Host>
          <p>文件呢？直接用用户仓库的 git stash 之类的？</p>
        </Host>
        <Guest>
          <p>
            绝对不碰用户的 <code>.git</code>。pylon 给每个工作区建一个独立的 bare 仓库，放在{" "}
            <code>~/.pylon/shadow/&lt;工作区路径的哈希&gt;.git</code>。同一个工作区的多个会话共享对象库，天然去重；每个会话用自己的
            index 文件，不会抢 <code>index.lock</code>。
          </p>
        </Guest>
        <Host>
          <p>怎么保证不受用户自己的 git 配置影响？</p>
        </Host>
        <Guest>
          <p>
            每条 git 命令都显式隔离：<code>GIT_DIR</code>、<code>GIT_WORK_TREE</code>、<code>GIT_INDEX_FILE</code>{" "}
            指向 shadow 仓库，系统和全局配置置空，hooks 指向 <code>/dev/null</code>。工作区里的{" "}
            <code>.gitignore</code> 照常生效，这其实是好事，<code>node_modules</code> 之类的不会被收进去。
          </p>
        </Guest>
        <Insert title="一次文件快照，只用 plumbing 命令">
          <Code>{`GIT_DIR=~/.pylon/shadow/<ws>.git  GIT_WORK_TREE=<workspace>  GIT_INDEX_FILE=…/index-<session>
GIT_CONFIG_NOSYSTEM=1  GIT_CONFIG_GLOBAL=/dev/null  GIT_TERMINAL_PROMPT=0

git add -A                                    # 写进本会话自己的 index
tree=$(git write-tree)
commit=$(git commit-tree $tree -m "pylon <session> <entry>")   # 不带 -p
git update-ref refs/pylon/<session>/<entry> $commit`}</Code>
        </Insert>
        <Host>
          <p>commit 不带父节点？git 不就是一条链吗？</p>
        </Host>
        <Guest>
          <p>
            带父节点的话，最新的 ref 会让整条历史永远可达，删掉旧 ref 也回收不了。不带父节点，每个快照只靠自己的 ref
            可达。超出保留窗口（当前路径最近 50 轮）就删 ref，gc 才能真正回收空间。
          </p>
          <p>
            gc 用 <code>--auto --prune=1.hour.ago</code>，绝不用 <code>--prune=now</code>，免得删掉别的会话刚写入、还没来得及建 ref
            的对象。
          </p>
        </Guest>
        <Host>
          <p>恢复的时候，是把整棵树 checkout 回去吗？</p>
        </Host>
        <Guest>
          <p>
            不是。只恢复两个快照之间变化了的路径：先用 <code>git diff --name-only</code>{" "}
            拿到列表，目标快照里有的就 checkout 回来，没有的就删掉，顺带清理变空的目录。没变过的文件一个都不碰，包括那一轮开始之前你手动做的改动。
          </p>
          <p>
            反过来也要说清楚：这段时间里只要文件变了，不管是谁改的，比如同一个工作区里的另一个会话，都会被一起拨回去。shadow git 只看得到文件内容，分不清是谁改的。
          </p>
        </Guest>
        <Host>
          <p>有哪些情况覆盖不到？</p>
        </Host>
        <Guest>
          <p>有几种，都会如实告诉用户：</p>
          <ul className="bullets">
            <li>没装 git：文件快照关闭，撤销只恢复对话和内核。</li>
            <li>第一次快照前会统计未被忽略的文件，超过 2 万个或 1GB 就对这个工作区关闭文件快照，提示补 .gitignore。</li>
            <li>超过 50MB 的单个文件写进 info/exclude，不跟踪。</li>
            <li>被 .gitignore 忽略的文件、嵌套仓库里的内容，不跟踪。</li>
            <li>
              工作区之外的写入只记一条 <code>files.uncovered</code>，撤销时列出来，但不恢复。
            </li>
            <li>网络请求、git push 这类外部副作用，当然也撤不回。</li>
          </ul>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(7)} index={7}>
        <Host>
          <p>三块拼起来，敲下 /undo 时具体发生了什么？</p>
        </Host>
        <Guest>
          <p>五步：</p>
          <ol className="numbered">
            <li>
              <strong>保存现场。</strong>预留 undo entry 的 id U；shadow git 拍一个快照 C；内核如果 dirty 就先补拍，再硬链接成{" "}
              <code>kernel/&lt;U&gt;</code>。
            </li>
            <li>
              <strong>写意图。</strong>原子写 <code>pending.json</code>，下一章会讲它。
            </li>
            <li>
              <strong>提交。</strong>追加 undo entry：parent 指向目标 turn 之前，记下 target、撤销前的 leaf（from_leaf）、C（files_from）。这时它成了新的
              leaf。
            </li>
            <li>
              <strong>恢复。</strong>文件按 diff 拨回目标 turn 的快照；停掉内核，用 <code>kernel/&lt;T&gt;</code>{" "}
              覆盖最新快照，下次执行时惰性启动并 revive。
            </li>
            <li>
              <strong>收尾。</strong>删掉 pending.json，按新路径重建上下文，给所有 attach 的客户端重放界面。
            </li>
          </ol>
        </Guest>
        <Host>
          <p>第一步保存现场，是为了重做？</p>
        </Host>
        <Guest>
          <p>
            对。而且重做栈不需要单独存。从 leaf 往上跳过 redo entry，如果碰到一条 undo entry，就能重做回它的 from_leaf；碰到别的就不能。
          </p>
          <p>撤销之后发了新 prompt，leaf 下面挂的是一个新的 turn，重做自然就不可用了，和编辑器的行为一样。</p>
        </Guest>
        <Insert title="撤销 / 重做走一遍（L 是第 2 轮结束时的 leaf）">
          <div className="table-scroll">
            <table className="data">
              <thead>
                <tr>
                  <th>操作</th>
                  <th>追加的 entry</th>
                  <th>状态回到</th>
                  <th>之后能重做吗</th>
                </tr>
              </thead>
              <tbody>
                <tr>
                  <td className="mono">/undo</td>
                  <td>U1，挂在 T2 之前，from_leaf = L</td>
                  <td>第 2 轮之前</td>
                  <td>能，回到 L</td>
                </tr>
                <tr>
                  <td className="mono">/undo</td>
                  <td>U2，挂在 T1 之前，from_leaf = U1</td>
                  <td>第 1 轮之前</td>
                  <td>能，回到 U1</td>
                </tr>
                <tr>
                  <td className="mono">/redo</td>
                  <td>R1，挂在 U1 下</td>
                  <td>第 2 轮之前</td>
                  <td>能（跳过 R1 碰到 U1），回到 L</td>
                </tr>
                <tr>
                  <td className="mono">/redo</td>
                  <td>R2，挂在 L 下</td>
                  <td>第 2 轮结束</td>
                  <td>不能</td>
                </tr>
                <tr>
                  <td>在 U1 之后发新 prompt</td>
                  <td>T3，挂在 U1 下</td>
                  <td>新的第 2 轮</td>
                  <td>不能</td>
                </tr>
              </tbody>
            </table>
          </div>
        </Insert>
        <Host>
          <p>一轮的边界是怎么定的？</p>
        </Host>
        <Guest>
          <p>
            只有用户发起、会改变状态的操作才算一轮：提交 prompt（包括 <code>!&lt;python&gt;</code>）和{" "}
            <code>!cmd</code>。<code>/compact</code>、<code>/clear</code> 不算。
          </p>
          <p>
            快照在每轮开始时拍，所以它包含两轮之间你手动做的改动，撤销不会抹掉它们。子 Agent
            的会话文件挂在父会话目录下，不建 turn、不拍内核快照，撤销以根会话为单位。如果还有后台任务在跑，撤销会直接报错，要先把它们停掉，因为后台任务还在改文件的时候没法谈“回到那一轮之前”。
          </p>
        </Guest>
        <Host>
          <p>有没有已知的坑？</p>
        </Host>
        <Guest>
          <p>
            有一个：撤销之后、重做之前，如果你手动改了这次 diff 范围内的文件，重做会覆盖这些手改。范围外的文件不受影响。
          </p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(8)} index={8}>
        <Host>
          <p>如果撤销进行到一半，daemon 崩了呢？</p>
        </Host>
        <Guest>
          <p>
            这就是 <code>pending.json</code> 的用处。它在提交之前写，在恢复完成之后删。下次加载会话时如果它还在，就看 leaf：
          </p>
          <ul className="bullets">
            <li>leaf 不是 pending 里记的那条 entry：崩在提交之前，什么都没发生，删掉它就行。</li>
            <li>leaf 就是那条 entry：已经提交，但没恢复完，把恢复步骤再执行一遍。</li>
          </ul>
        </Guest>
        <Host>
          <p>重复执行安全吗？</p>
        </Host>
        <Guest>
          <p>
            安全，因为恢复是幂等的：文件按目标快照 checkout，内核快照整份覆盖，执行几次结果都一样。
          </p>
          <p>
            这是整个持久化里唯一一段专门的崩溃恢复代码。之所以值得写，是因为这个场景真的会发生：撤销要跑 git，可能要好几秒，这期间按 Ctrl+C、杀进程都很正常。这和前面没写的那些修复正好相反，那些场景在本地几乎遇不到。
          </p>
        </Guest>
      </ChapterSection>

      <ChapterSection chapter={ch(9)} index={9}>
        <Host>
          <p>最后，能不能用一张表把这期的取舍收一下？</p>
        </Host>
        <Insert title="本期取舍">
          <div className="table-scroll">
            <table className="data tradeoffs">
              <thead>
                <tr>
                  <th>选择</th>
                  <th>换来</th>
                  <th>代价</th>
                </tr>
              </thead>
              <tbody>
                {TRADEOFFS.map(([choice, gain, cost]) => (
                  <tr key={choice}>
                    <th scope="row">{choice}</th>
                    <td>{gain}</td>
                    <td>{cost}</td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </Insert>
        <Host>
          <p>还有什么没想清楚的？</p>
        </Host>
        <Guest>
          <p>设计文档最后列了四件待验证的事：</p>
          <ol className="numbered">
            <li>
              dill 的 <code>recurse</code> 模式下，REPL 里定义的函数和类能恢复到什么程度，需要更多真实用例确认。
            </li>
            <li>
              在 1 万到 5 万个文件的仓库上，每轮开始时的 <code>git add -A</code> 会不会明显拖慢首 token。如果会，就和模型请求并行跑，只要保证在第一个工具调用之前完成。
            </li>
            <li>被放弃的分支对会话文件体积的实际影响。</li>
            <li>每轮内核快照的实际磁盘占用，再据此调整保留份数。</li>
          </ol>
        </Guest>
        <Host>
          <p>下期聊什么？</p>
        </Host>
        <Guest>
          <p>
            聊权限。今天讲的撤销是“做错了能回来”，下期讲“哪些事根本不该让它做”：沙箱、审批，还有 auto 模式里那个审查模型。
          </p>
        </Guest>
        <Host>
          <p>好，那我们下期见。</p>
        </Host>
      </ChapterSection>
    </>
  )
}

export const ep01: Episode = {
  slug: "ep01",
  no: "01",
  topic: "持久化",
  title: "倒带键是怎么做出来的",
  summary:
    "撤销一轮时，对话、Python 变量和工作区文件要一起回去。这期从一个只追加的树形 JSONL 讲起，讲到按变量的 dill 快照、用户看不见的 shadow git，以及每一处选择背后放弃了什么。",
  minutes: 25,
  chapters: CHAPTERS,
  sources: [
    "docs/persistence-design.md",
    "zig/engine/session/journal.zig",
    "zig/engine/session/session.zig",
    "zig/engine/session/rewind.zig",
    "zig/engine/session/shadow_git.zig",
    "zig/engine/session/store.zig",
    "zig/engine/kernel/bridge.zig",
    "python/ptc_worker/state.py",
  ],
  Transcript,
}
