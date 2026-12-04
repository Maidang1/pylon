import { POSTS } from "./Blog"
import { EPISODES, UPCOMING_EPISODES } from "./Podcast"

export function TechIndex() {
  return (
    <>
      <section className="intro">
        <h1>pylon 是怎么做出来的</h1>
        <p>
          同一批主题，两种读法。文章配图、讲得通俗，适合第一次了解；播客是一问一答，细节和取舍更多。内容对应仓库当前的代码。
        </p>
      </section>

      <section className="section">
        <h2>文章</h2>
        <ul className="index-list">
          {POSTS.map((post) => (
            <li key={post.slug}>
              <a href={`#tech/blog/${post.slug}`}>{post.title}</a>
              <span className="index-meta">
                {post.topic} · {post.figures} 张图
              </span>
              <p>{post.summary}</p>
            </li>
          ))}
        </ul>
      </section>

      <section className="section">
        <h2>播客</h2>
        <ul className="index-list">
          {EPISODES.map((ep) => (
            <li key={ep.slug}>
              <a href={`#tech/${ep.slug}`}>
                EP{ep.no} · {ep.title}
              </a>
              <span className="index-meta">{ep.topic}</span>
              <p>{ep.summary}</p>
            </li>
          ))}
          {UPCOMING_EPISODES.map(([title, summary], i) => (
            <li key={title} className="index-upcoming">
              <span>
                EP{String(EPISODES.length + i + 1).padStart(2, "0")} · {title}
              </span>
              <span className="index-meta">待录制</span>
              <p>{summary}</p>
            </li>
          ))}
        </ul>
      </section>

      <p className="muted">
        想直接看表格和接口？<a href="#tech/reference">技术速查</a>按模块列出了源码地图、协议帧和关键常量。
      </p>
    </>
  )
}
