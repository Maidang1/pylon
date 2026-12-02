import type { Post } from "../components/Blog"
import { ChapterNav, PrevNext } from "../components/Reading"
import { permissionsPost } from "../posts/permissions"
import { persistencePost } from "../posts/persistence"

export const POSTS: Post[] = [persistencePost, permissionsPost]

const link = (post: Post | undefined, label: string) => post && { href: `#tech/blog/${post.slug}`, label, title: post.title }

export function PostPage({ post }: { post: Post }) {
  const { Body } = post
  const at = POSTS.indexOf(post)

  return (
    <article className="wrap pod">
      <header className="ep-head post-head">
        <a className="back-link" href="#tech">
          ← 技术实现
        </a>
        <p className="eyebrow">技术博客 · {post.topic}</p>
        <h1>{post.title}</h1>
        <p className="lede">{post.summary}</p>
        <p className="ep-meta">
          约 {post.minutes} 分钟阅读 · {post.figures} 张图
        </p>
        <div className="tldr">
          <p className="tldr-title">三句话版本</p>
          <ol>
            {post.tldr.map((t) => (
              <li key={t}>{t}</li>
            ))}
          </ol>
        </div>
      </header>

      <div className="doc-grid">
        <ChapterNav chapters={post.chapters} title="目录" />

        <div className="post-body">
          <Body />
          <PrevNext prev={link(POSTS[at - 1], "上一篇")} next={link(POSTS[at + 1], "下一篇")} />
        </div>
      </div>
    </article>
  )
}
