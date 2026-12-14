import { useEffect, useRef, useState, type PointerEvent } from "react"
import { prefersReducedMotion } from "../components/Motion"
import { approvalTime, chapters, duration, frameAt, passedTime, redoTime, type Actions, type Focus } from "./story"

const neutral = { yaw: 0, pitch: 0, spread: 0, pointerX: 0, pointerY: 0 }
export type Motion = typeof neutral & { time: number, transition?: boolean, invalidate?: () => void }

export function useShowcaseController() {
  const stage = useRef<HTMLDivElement>(null)
  const [visible, setVisible] = useState(false)
  const [ready, setReady] = useState(false)
  const [reduced, setReduced] = useState(prefersReducedMotion)
  const [playing, setPlaying] = useState(() => !prefersReducedMotion())
  const [focus, setFocus] = useState<Focus>(null)
  const [rejected, setRejected] = useState(false)
  const [time, setTime] = useState(reduced ? chapters[0].preview : 0)
  const motion = useRef<Motion>({ ...neutral, time })
  const drag = useRef<{ x: number, y: number, yaw: number, pitch: number, spread: number, layer: boolean } | null>(null)

  useEffect(() => {
    const media = matchMedia("(prefers-reduced-motion: reduce)")
    function change() {
      setReduced(media.matches)
      if (media.matches) setPlaying(false)
    }
    let inView = false
    function check() { setVisible(inView && !document.hidden) }
    const observer = new IntersectionObserver(([entry]) => {
      inView = !!entry?.isIntersecting
      check()
    })
    observer.observe(stage.current!)
    media.addEventListener("change", change)
    document.addEventListener("visibilitychange", check)
    return () => {
      observer.disconnect()
      media.removeEventListener("change", change)
      document.removeEventListener("visibilitychange", check)
    }
  }, [])

  // One clock for the camera, text and scrubber. Only publish text changes at 10 Hz.
  useEffect(() => {
    if (!playing || !visible || !ready) return
    const clock = motion.current
    let previous = performance.now()
    let id: number
    let lastTick = -1
    function tick(now: number) {
      clock.time = (clock.time + Math.max(0, now - previous) / 1000) % duration
      previous = now
      clock.invalidate?.()
      const next = Math.floor(clock.time * 10)
      if (next !== lastTick) setTime(next / 10)
      lastTick = next
      id = requestAnimationFrame(tick)
    }
    id = requestAnimationFrame(tick)
    return () => cancelAnimationFrame(id)
  }, [playing, visible, ready])

  function seek(seconds: number, play = false, transition = false) {
    setRejected(false)
    setFocus(null)
    setPlaying(play)
    Object.assign(motion.current, neutral, { time: seconds, transition })
    motion.current.invalidate?.()
    setTime(seconds)
  }

  const manual = reduced || !ready
  const actions: Actions = {
    pause: () => setPlaying(false),
    jump: id => seek(chapters.find(c => c.id === id)!.preview, false, true),
    focus: panel => {
      setPlaying(false)
      setFocus(panel === focus ? null : panel)
    },
    approve: () => seek(manual ? passedTime : approvalTime, !manual),
    reject: () => {
      seek(19.5)
      setRejected(true)
    },
    restore: redo => seek(redo ? redoTime + 0.6 : 25, false, true),
    replay: () => seek(0, ready),
  }

  function pointerDown(e: PointerEvent<HTMLElement>) {
    if (!e.isPrimary || e.button !== 0 || (e.target as Element).closest("button,a,input")) return
    const { yaw, pitch, spread } = motion.current
    drag.current = { x: e.clientX, y: e.clientY, yaw, pitch, spread, layer: !!(e.target as Element).closest("[data-layer]") }
    e.currentTarget.setPointerCapture(e.pointerId)
  }

  function pointerMove(e: PointerEvent<HTMLElement>) {
    const d = drag.current
    const current = motion.current
    const rect = e.currentTarget.getBoundingClientRect()
    if (d && e.isPrimary) {
      const x = (e.clientX - d.x) / rect.width
      const y = (e.clientY - d.y) / rect.height
      if (Math.abs(x) + Math.abs(y) < 0.008) return
      setPlaying(false)
      if (d.layer) {
        current.spread = Math.max(-0.55, Math.min(1, d.spread + (x - y) * 3))
      } else {
        current.yaw = Math.max(-0.55, Math.min(0.55, d.yaw + x * 1.8))
        current.pitch = Math.max(-0.32, Math.min(0.32, d.pitch + y))
      }
    } else if (e.pointerType === "mouse" && !reduced && playing) {
      current.pointerX = ((e.clientX - rect.left) / rect.width - 0.5) * 0.13
      current.pointerY = ((e.clientY - rect.top) / rect.height - 0.5) * 0.1
    }
    current.invalidate?.()
  }

  return {
    stage, motion, playing, ready, setReady, reduced,
    screen: { frame: frameAt(time), focus, rejected, actions },
    seek,
    toggle: () => playing ? setPlaying(false) : seek(time >= duration ? 0 : time, true),
    gestures: {
      onPointerDown: pointerDown, onPointerMove: pointerMove,
      onLostPointerCapture: () => { drag.current = null },
      onPointerLeave: () => {
        motion.current.pointerX = motion.current.pointerY = 0
        motion.current.invalidate?.()
      },
    },
  }
}
