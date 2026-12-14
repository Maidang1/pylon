import { useEffect, useState } from "react"
import { Icon } from "./components/Icon"
import { PylonMark } from "./components/Logo"
import { ThemeToggle } from "./components/ThemeToggle"
import { Features } from "./pages/Features"
import { POSTS, PostPage } from "./pages/Blog"
import { EPISODES, EpisodePage } from "./pages/Podcast"
import { RESEARCH, ResearchIndex } from "./pages/Research"
import { TechIndex } from "./pages/TechIndex"
import { Parity } from "./pages/Parity"
import { workflows, WorkflowPage } from "./pages/Workflows"
import { Tech } from "./pages/Tech"
import { Configuration } from "./pages/Configuration"

const REPO_URL = "https://github.com/Maidang1/pylon"

type Tab = "features" | "tech" | "research"

const TABS: { id: Tab; label: string }[] = [
  { id: "features", label: "功能概览" },
  { id: "tech", label: "技术实现" },
  { id: "research", label: "技术调研" },
]

/** `#tech/...` and `#research/...` are page routes; any other hash (e.g. `#start`) stays on features. */
function routeFromHash(): string {
  const hash = window.location.hash
  const isPage = ["tech", "research"].some((t) => hash === `#${t}` || hash.startsWith(`#${t}/`))
  return isPage ? hash.slice(1) : "features"
}

function tabOf(route: string): Tab {
  return route === "features" ? "features" : route.startsWith("research") ? "research" : "tech"
}

function Page({ route }: { route: string }) {
  route = route.split("?")[0]!
  if (route === "tech/configuration") return <Configuration />
  if (route === "features") return <Features />
  if (route === "research/agent-parity") return <Parity />
  if (route.startsWith("research")) {
    const note = RESEARCH.posts.find((p) => route === `research/${p.slug}`)
    return note ? <PostPage post={note} shelf={RESEARCH} /> : <ResearchIndex />
  }
  if (route === "tech/reference") return <Tech />
  const topic = workflows.find(topic => route === `tech/workflows/${topic.slug}`)
  if (topic) return <WorkflowPage topic={topic} />
  const post = POSTS.find((p) => route === `tech/blog/${p.slug}`)
  if (post) return <PostPage post={post} />
  const episode = EPISODES.find((ep) => route === `tech/${ep.slug}`)
  return episode ? <EpisodePage episode={episode} /> : <TechIndex />
}

export function App() {
  const [route, setRoute] = useState(routeFromHash)
  const tab = tabOf(route)

  useEffect(() => {
    let current = routeFromHash()
    const onHash = () => {
      const next = routeFromHash()
      // In-page anchors like #start keep the route; only real page changes reset the scroll.
      if (next === current) return
      current = next
      setRoute(next)
      window.scrollTo({ top: 0 })
    }
    window.addEventListener("hashchange", onHash)
    return () => window.removeEventListener("hashchange", onHash)
  }, [])

  return (
    <div className="page" id="features">
      <header className="site-head">
        <a className="site-brand" href="#features" aria-label="pylon 首页">
          <PylonMark size={34} />
          <span className="site-name">pylon</span>
        </a>
        <nav className="site-nav" aria-label="页面">
          {TABS.map((t) => (
            <a key={t.id} href={`#${t.id}`} aria-current={tab === t.id ? "page" : undefined}>
              {t.label}
            </a>
          ))}
        </nav>
        <div className="site-actions">
          <a href={REPO_URL} aria-label="GitHub" target="_blank" rel="noreferrer">
            <svg aria-hidden="true" viewBox="0 0 16 16" width="19" height="19" fill="currentColor">
              <path d="M8 0a8 8 0 0 0-2.53 15.59c.4.07.55-.17.55-.38v-1.49c-2.23.48-2.7-.95-2.7-.95-.36-.93-.89-1.17-.89-1.17-.73-.49.05-.48.05-.48.81.06 1.23.83 1.23.83.71 1.22 1.87.87 2.33.66.07-.51.28-.87.51-1.07-1.78-.2-3.65-.89-3.65-3.96 0-.88.31-1.59.83-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82a7.7 7.7 0 0 1 4 0c1.53-1.03 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.52.56.83 1.27.83 2.15 0 3.08-1.88 3.75-3.66 3.95.29.25.54.74.54 1.49v2.19c0 .21.15.46.55.38A8 8 0 0 0 8 0Z" />
            </svg>
            <span>GitHub</span>
            <Icon name="diagonal" size={13} />
          </a>
          <ThemeToggle />
        </div>
      </header>
      <main>
        <Page route={route} />
      </main>
      <footer className="site-foot">pylon · 本地单用户 PTC-first 编程 Agent 原型 · Zig 0.17.1 · Python 3.12 · 原生 OpenTUI</footer>
    </div>
  )
}
