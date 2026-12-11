import type { Post } from "../components/Blog"
import { ChapterNav, PrevNext } from "../components/Reading"
import { efficiencyPost } from "../posts/efficiency"
import { permissionsPost } from "../posts/permissions"
import { persistencePost } from "../posts/persistence"

export const POSTS: Post[] = [efficiencyPost, persistencePost, permissionsPost]

/** A list of articles sharing one route prefix and one back link. */
export type Shelf = { posts: Post[]; base: string; back: [href: string, label: string]; kind: string }

export const BLOG: Shelf = { posts: POSTS, base: "#tech/blog/", back: ["#tech", "技术实现"], kind: "技术博客" }

export function PostPage({ post, shelf = BLOG }: { post: Post; shelf?: Shelf }) {
  const { Body } = post
  const { posts, base, back, kind } = shelf
  const at = posts.indexOf(post)
  const link = (p: Post | undefined, label: string) => p && { href: `${base}${p.slug}`, label, title: p.title }

  return (
    <article className="wrap pod">
      <header className="ep-head post-head">
        <a className="back-link" href={back[0]}>
          ← {back[1]}
        </a>
        <p className="eyebrow">
          {kind} · {post.topic}
        </p>
        <h1>{post.title}</h1>
        <p className="lede">{post.summary}</p>
        <p className="ep-meta">
          约 {post.minutes} 分钟阅读 · {post.figures} 张图
        </p>
        {post.meta && <p className="ep-meta">{post.meta}</p>}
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
          <PrevNext prev={link(posts[at - 1], "上一篇")} next={link(posts[at + 1], "下一篇")} />
        </div>
      </div>
    </article>
  )
}
