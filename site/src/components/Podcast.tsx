import type { ReactNode } from "react"
import type { Chapter } from "./Reading"

/** Building blocks for podcast-style transcripts on the tech tab. */

export type { Chapter }

export type Episode = {
  slug: string
  no: string
  topic: string
  title: string
  summary: string
  minutes: number
  chapters: Chapter[]
  sources: string[]
  Transcript: () => ReactNode
}

function Line({ who, children }: { who: "host" | "guest"; children: ReactNode }) {
  return (
    <div className={`line line-${who}`}>
      <span className="speaker">{who === "host" ? "主持" : "嘉宾"}</span>
      <div className="line-text">{children}</div>
    </div>
  )
}

export function Host({ children }: { children: ReactNode }) {
  return <Line who="host">{children}</Line>
}

export function Guest({ children }: { children: ReactNode }) {
  return <Line who="guest">{children}</Line>
}

/** A boxed aside between lines: code, a table, a diagram. */
export function Insert({ title, children }: { title: string; children: ReactNode }) {
  return (
    <aside className="insert">
      <p className="insert-title">{title}</p>
      {children}
    </aside>
  )
}

export function ChapterSection({ chapter, index, children }: { chapter: Chapter; index: number; children: ReactNode }) {
  return (
    <section id={chapter.id} className="chapter">
      <header className="chapter-head">
        <span className="chapter-no">{String(index + 1).padStart(2, "0")}</span>
        <h2>{chapter.title}</h2>
      </header>
      {children}
    </section>
  )
}

export function Code({ children }: { children: string }) {
  return (
    <pre className="code">
      <code>{children}</code>
    </pre>
  )
}
