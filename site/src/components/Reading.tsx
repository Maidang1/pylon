/** Shared pieces of the long-form tech pages (podcast episodes and blog posts). */

export type Chapter = { id: string; title: string }

export function scrollTo(id: string) {
  const smooth = !window.matchMedia("(prefers-reduced-motion: reduce)").matches
  document.getElementById(id)?.scrollIntoView({ behavior: smooth ? "smooth" : "auto", block: "start" })
}

const pad = (n: number) => String(n).padStart(2, "0")

/** Table of contents under a long-form page's header. */
export function ChapterNav({ chapters, title = "章节" }: { chapters: Chapter[]; title?: string }) {
  return (
    <nav className="toc" aria-label={title}>
      <p className="toc-title">{title}</p>
      <ol>
        {chapters.map((c, i) => (
          <li key={c.id}>
            <button type="button" onClick={() => scrollTo(c.id)}>
              <span className="toc-no">{pad(i + 1)}</span>
              {c.title}
            </button>
          </li>
        ))}
      </ol>
    </nav>
  )
}

type Linkable = { href: string; label: string; title: string }

/** Previous / next links at the end of a long-form page. */
export function PrevNext({ prev, next }: { prev?: Linkable; next?: Linkable }) {
  if (!prev && !next) return null
  return (
    <nav className="ep-nav" aria-label="上一篇和下一篇">
      {prev ? (
        <a href={prev.href}>
          <span className="ep-meta">← {prev.label}</span>
          {prev.title}
        </a>
      ) : (
        <span />
      )}
      {next ? (
        <a href={next.href} className="ep-nav-next">
          <span className="ep-meta">{next.label} →</span>
          {next.title}
        </a>
      ) : null}
    </nav>
  )
}
