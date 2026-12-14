import { Component, lazy, memo, Suspense, useState, type ReactNode } from "react"
import { Icon } from "../components/Icon"
import { Layer, hasLayers } from "./Layers"
import { chapters, duration } from "./story"
import { TerminalScreen } from "./TerminalScreen"
import { useShowcaseController } from "./useShowcaseController"
import "./showcase.css"

const Scene = lazy(() => import("./Scene"))

class SceneBoundary extends Component<{ onFailure: () => void, children: ReactNode }, { failed: boolean }> {
  state = { failed: false }
  static getDerivedStateFromError() { return { failed: true } }
  componentDidCatch() { this.props.onFailure() }
  render() { return this.state.failed ? null : this.props.children }
}

const Landscape = memo(function Landscape() {
  return <svg className="show-landscape" aria-hidden="true" viewBox="0 0 1440 550" preserveAspectRatio="none">
    {Array.from({ length: 52 }, (_, i) =>
      <path key={i} d={`M-40 ${180 + 6 * i} C 180 ${120 + i * 9} 240 ${550 - 4 * i} 580 360 S 900 ${510 - i * 6} 1120 ${320 + i * 2} S 1320 ${100 + i * 9} 1480 ${145 + i * 6}`} />
    )}
  </svg>
})

export function ProductShowcase() {
  const controller = useShowcaseController()
  const { screen, playing } = controller
  const { time, chapter } = screen.frame
  const [flat, setFlat] = useState(() => !document.createElement("canvas").getContext("webgl2"))
  const flatLayers = flat && hasLayers(screen)
  return <section className="showcase" aria-label="Pylon 交互式产品演示">
    <Landscape />
    <div className="show-title">
      <h1>Meet pylon<span>.</span></h1>
      <p key={chapter.id}>{chapter.caption}</p>
    </div>
    <div className="show-stage" ref={controller.stage} {...(flat ? {} : controller.gestures)}>
      {(!controller.ready || flat) && <div className={`show-flat ${flatLayers ? "layered" : ""}`}>
        <TerminalScreen {...screen} />
        {flatLayers && <aside><Layer index={0} {...screen} /><Layer index={1} {...screen} /></aside>}
      </div>}
      {!flat && <SceneBoundary onFailure={() => { controller.setReady(false); setFlat(true) }}>
        <Suspense fallback={null}>
          <Scene motion={controller.motion} screen={screen} onReady={controller.setReady} reduced={controller.reduced} />
        </Suspense>
      </SceneBoundary>}
    </div>
    <div className="show-bottom">
      <div className="show-hint">
        {flat ? "选择章节，查看演示" : screen.focus ? "再次点击返回全景" : hasLayers(screen) ? "拖动图层调整间距" : "拖动旋转 · 点击命令探索"}
      </div>
      <div className="show-player">
        {!flat && <button className="show-toggle" aria-label={playing ? "暂停" : "继续播放"} onClick={controller.toggle} title={playing ? "暂停" : "继续播放"}>
          <svg viewBox="0 0 20 20" width="18" height="18" aria-hidden="true">
            <path fill="currentColor" d={playing ? "M4 3h4v14H4zm8 0h4v14h-4z" : "M5 2l13 8-13 8z"}/>
          </svg>
        </button>}
        <div className="show-chapters">
          {chapters.map(item =>
            <button key={item.id} aria-current={item === chapter ? "step" : undefined}
              onClick={() => screen.actions.jump(item.id)}>{item.label}</button>
          )}
        </div>
        {!flat && <output>0:{String(Math.floor(time)).padStart(2, "0")}</output>}
      </div>
      <input className="show-position" type="range" aria-label="演示进度（秒）" min={0} max={duration} value={time} step={0.1}
        style={{ backgroundSize: `${time / duration * 100}% 2px, 100% 2px` }}
        onChange={e => controller.seek(e.target.valueAsNumber)} />
      <div className="show-actions">
        <a href="#start">快速开始 <Icon name="arrow" size={16} /></a>
        <a href="#demo">亲手体验 <Icon name="arrow" size={16} /></a>
      </div>
    </div>
  </section>
}
