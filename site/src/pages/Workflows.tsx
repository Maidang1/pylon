import { Icon } from "../components/Icon"
import { ChapterNav, PrevNext } from "../components/Reading"
import { PostSection } from "../components/Blog"
import type { Workflow } from "../workflows/types"
import { goals } from "../workflows/goals"
import { factory } from "../workflows/factory"
import { sessions } from "../workflows/sessions"
import { clients } from "../workflows/clients"
import { models } from "../workflows/models"
import { workspace } from "../workflows/workspace"

export const workflows = [goals, factory, sessions, clients, models, workspace]

const exampleCommands = {
  goals: "/goal status",
  factory: "/rlm",
  sessions: "/fork --turn 12",
  clients: "pylon-agent acp",
  models: "/models",
  workspace: "/review",
}

function workflowUrl(topic: Workflow) {
  return `#tech/workflows/${topic.slug}`
}

export function WorkflowList() {
  return (
    <ul className="workflow-list">
      {workflows.map(topic => (
        <li key={topic.slug}>
          <a href={workflowUrl(topic)}>
            <span className="workflow-icon" data-command={exampleCommands[topic.slug]} aria-hidden="true">
              <Icon name={topic.slug} size={22} />
            </span>
            <Icon name="diagonal" size={16} />
            {topic.title}
          </a>
          <p>{topic.summary}</p>
        </li>
      ))}
    </ul>
  )
}

export function WorkflowPage({ topic }: { topic: Workflow }) {
  const sections = [...topic.sections, {
    title: "对照源码与测试",
    body: <>
      <ul className="bullets">{topic.files.map(path => <li key={path}><code>{path}</code></li>)}</ul>
      <a href="#research/agent-parity">查看命令对照与支持范围 →</a>
    </>,
  }]
  const chapters = sections.map(({ title }, i) => ({ title, id: `${topic.slug}-${i + 1}` }))
  const at = workflows.indexOf(topic)
  const link = (w: Workflow | undefined, label: string) => w && { href: workflowUrl(w), title: w.title, label }
  return <article className="wrap pod">
    <header className="ep-head post-head">
      <a className="back-link" href="#tech">← 技术实现</a>
      <h1>{topic.title}</h1>
      <p className="lede">{topic.summary}</p>
    </header>
    <div className="doc-grid">
      <ChapterNav chapters={chapters} title="目录" />
      <div className="post-body">
        {sections.map((section, i) => <PostSection key={section.title} chapter={chapters[i]!} index={i}>
          {section.body}
        </PostSection>)}
        <PrevNext prev={link(workflows[at - 1], "上一篇")} next={link(workflows[at + 1], "下一篇")} />
      </div>
    </div>
  </article>
}
