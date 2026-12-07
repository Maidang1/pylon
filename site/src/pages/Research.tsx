import { codexGuardianNote } from "../research/codex-guardian"
import type { Shelf } from "./Blog"

export const RESEARCH: Shelf = {
  posts: [codexGuardianNote],
  base: "#research/",
  back: ["#research", "技术调研分析"],
  kind: "技术调研",
}

export function ResearchIndex() {
  return (
    <>
      <section className="intro">
        <h1>别人是怎么做的</h1>
        <p>
          做 pylon 的过程中读过的其他编程 agent 的源码和设计。每篇都标明了读的是哪个版本，结论对应那一版的代码；最后一节会拿来和 pylon
          的做法对照。
        </p>
      </section>

      <section className="section">
        <h2>源码解析</h2>
        <ul className="index-list">
          <li><a href="#research/agent-parity">Prime Agent 与 Pylon 功能对照</a><p>按命令查找 Prime Agent、Codex、Claude Code 的功能对照、当前入口和取舍理由。</p></li>
          {RESEARCH.posts.map((post) => (
            <li key={post.slug}>
              <a href={`${RESEARCH.base}${post.slug}`}>{post.title}</a>
              <span className="index-meta">
                {post.topic} · {post.figures} 张图
              </span>
              <p>{post.summary}</p>
            </li>
          ))}
        </ul>
      </section>
    </>
  )
}
