import type { ReactNode } from "react"
import type { Chapter } from "./Reading"

/** Building blocks for blog-style articles on the tech tab. */

export type Post = {
  slug: string
  topic: string
  title: string
  summary: string
  minutes: number
  figures: number
  chapters: Chapter[]
  /** The three-sentence version shown above the article. */
  tldr: string[]
  /** Extra line under the reading time, e.g. the source version a research note was read against. */
  meta?: ReactNode
  Body: () => ReactNode
}

export function PostSection({ chapter, index, children }: { chapter: Chapter; index: number; children: ReactNode }) {
  return (
    <section id={chapter.id} className="post-section">
      <h2>
        <span className="post-no">{String(index + 1).padStart(2, "0")}</span>
        {chapter.title}
      </h2>
      {children}
    </section>
  )
}

/** A numbered diagram. `width`/`height` are the SVG viewBox; `label` is its accessible description. */
export function Figure({
  n,
  caption,
  label,
  width,
  height,
  children,
}: {
  n: number
  caption: ReactNode
  label: string
  width: number
  height: number
  children: ReactNode
}) {
  return (
    <figure className="fig">
      <div className="diagram-scroll">
        <svg className="diagram fig-svg" viewBox={`0 0 ${width} ${height}`} role="img" aria-label={label}>
          {children}
        </svg>
      </div>
      <figcaption>
        <span className="fig-no">图 {n}</span>
        {caption}
        <span className="fig-hint">（左右滑动查看完整图）</span>
      </figcaption>
    </figure>
  )
}

/** Arrowhead markers for one figure: `${id}-ink`, `${id}-accent`, `${id}-allow`, `${id}-deny`, `${id}-muted`. */
export function Arrows({ id }: { id: string }) {
  const kinds = ["ink", "accent", "allow", "deny", "muted"] as const
  return (
    <defs>
      {kinds.map((k) => (
        <marker key={k} id={`${id}-${k}`} viewBox="0 0 10 10" refX="9" refY="5" markerWidth="7" markerHeight="7" orient="auto-start-reverse">
          <path d="M0 0 10 5 0 10z" className={`d-head-${k}`} />
        </marker>
      ))}
    </defs>
  )
}

/** "打个比方" — the everyday analogy for a mechanism. */
export function Analogy({ children }: { children: ReactNode }) {
  return (
    <aside className="analogy">
      <p className="analogy-title">打个比方</p>
      {children}
    </aside>
  )
}

/** A line quoted from source code or docs, with an optional translation. */
export function Quote({ children, zh }: { children: ReactNode; zh?: ReactNode }) {
  return (
    <blockquote className="quote">
      <p>{children}</p>
      {zh && <p className="quote-zh">{zh}</p>}
    </blockquote>
  )
}

export function Code({ children }: { children: string }) {
  return (
    <pre className="code">
      <code>{children}</code>
    </pre>
  )
}
