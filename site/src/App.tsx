import { useEffect, useState } from "react"
import { PylonMark } from "./components/Logo"
import { ThemeToggle } from "./components/ThemeToggle"
import { Features } from "./pages/Features"
import { POSTS, PostPage } from "./pages/Blog"
import { EPISODES, EpisodePage } from "./pages/Podcast"
import { TechIndex } from "./pages/TechIndex"
import { Tech } from "./pages/Tech"

const REPO_URL = "https://github.com/Maidang1/pylon"

type Tab = "features" | "tech"

const TABS: { id: Tab; label: string }[] = [
  { id: "features", label: "功能" },
  { id: "tech", label: "技术实现" },
]

/** `#tech`, `#tech/blog/<post>`, `#tech/<episode>` and `#tech/reference` are tech routes; any other hash (e.g. `#start`) stays on features. */
function routeFromHash(): string {
  const hash = window.location.hash
  return hash === "#tech" || hash.startsWith("#tech/") ? hash.slice(1) : "features"
}

function Page({ route }: { route: string }) {
  if (route === "features") return <Features />
  if (route === "tech/reference") return <Tech />
  const post = POSTS.find((p) => route === `tech/blog/${p.slug}`)
  if (post) return <PostPage post={post} />
  const episode = EPISODES.find((ep) => route === `tech/${ep.slug}`)
  return episode ? <EpisodePage episode={episode} /> : <TechIndex />
}

export function App() {
  const [route, setRoute] = useState(routeFromHash)
  const tab: Tab = route === "features" ? "features" : "tech"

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
    <div className="page">
      <header className="site-head">
        <a className="site-brand" href="#features" aria-label="pylon 首页">
          <PylonMark size={34} />
          <span className="site-brand-text">
            <span className="site-name">pylon</span>
            <span className="site-sub">PTC-first 编程 Agent</span>
          </span>
        </a>
        <nav className="site-nav" aria-label="页面">
          {TABS.map((t) => (
            <a key={t.id} href={`#${t.id}`} aria-current={tab === t.id ? "page" : undefined}>
              {t.label}
            </a>
          ))}
          <a href={REPO_URL} target="_blank" rel="noreferrer">
            GitHub
          </a>
          <ThemeToggle />
        </nav>
      </header>
      <main>
        <Page route={route} />
      </main>
      <footer className="site-foot">pylon · 本地单用户 PTC-first 编程 Agent 原型 · Zig 0.16 · Python 3.12 · Bun + OpenTUI</footer>
    </div>
  )
}
