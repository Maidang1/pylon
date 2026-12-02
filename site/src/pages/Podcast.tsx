import type { Episode } from "../components/Podcast"
import { ChapterNav, PrevNext } from "../components/Reading"
import { ep01 } from "../episodes/ep01"
import { ep02 } from "../episodes/ep02"

export const EPISODES: Episode[] = [ep01, ep02]

export const UPCOMING_EPISODES: [string, string][] = [
  ["Python 内核与 host call", "一个 cell 从模型到 Python 再回到 Zig：协议 fd 隔离、host_call 帧，以及 Esc 按下去之后 SIGINT 和 interrupt 帧怎么配合。"],
  ["Agent loop 与上下文", "daemon 自己维护历史：步数上限、输出截断、自动压缩和 /refine。"],
  ["子 Agent 与后台任务", "rlm.gather 怎么并行跑完整的 agent loop，以及深度、并发和级联中断。"],
]

const link = (ep: Episode | undefined, label: string) =>
  ep && { href: `#tech/${ep.slug}`, label: `${label} EP${ep.no}`, title: ep.title }

export function EpisodePage({ episode }: { episode: Episode }) {
  const { Transcript } = episode
  const at = EPISODES.indexOf(episode)

  return (
    <article className="wrap pod">
      <header className="ep-head">
        <a className="back-link" href="#tech">
          ← 技术实现
        </a>
        <p className="eyebrow">
          播客 · EP{episode.no} · {episode.topic}
        </p>
        <h1>{episode.title}</h1>
        <p className="lede">{episode.summary}</p>
        <dl className="ep-facts">
          <div>
            <dt>主持</dt>
            <dd>替你提问的人</dd>
          </div>
          <div>
            <dt>嘉宾</dt>
            <dd>pylon 开发者</dd>
          </div>
          <div>
            <dt>时长</dt>
            <dd>
              {episode.chapters.length} 章 · 约 {episode.minutes} 分钟阅读
            </dd>
          </div>
          <div>
            <dt>对应代码</dt>
            <dd className="mono">feat/persistence</dd>
          </div>
        </dl>
      </header>

      <div className="doc-grid">
        <ChapterNav chapters={episode.chapters} />

        <div className="transcript">
          <Transcript />

          <section className="show-notes">
            <h2>节目笔记</h2>
            <p>本期涉及的设计文档和源码：</p>
            <ul className="source-list">
              {episode.sources.map((s) => (
                <li key={s} className="mono">
                  {s}
                </li>
              ))}
            </ul>
          </section>

          <PrevNext prev={link(EPISODES[at - 1], "上一期")} next={link(EPISODES[at + 1], "下一期")} />
        </div>
      </div>
    </article>
  )
}
