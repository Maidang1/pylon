import { useEffect, useRef } from "react"
import type { Phase } from "./Terminal"

/** A short wave travels across the terminal traces on each action, then settles. */
export function Signal({ phase, run }: { phase: Phase; run: number }) {
  const canvas = useRef<HTMLCanvasElement>(null)

  useEffect(() => {
    const el = canvas.current!
    const ctx = el.getContext("2d")!
    const reduced = window.matchMedia("(prefers-reduced-motion: reduce)")
    const direction = phase === "undone" || phase === "rejected" ? -1 : 1
    const duration = phase === "running" ? 1450 : 3200
    let width = 0, height = 0, frame = 0
    let start = performance.now()
    let pointer = -1

    function paint(now: number) {
      cancelAnimationFrame(frame)
      const t = reduced.matches ? 1 : Math.min(1, Math.max(0, (now - start) / duration))
      const center = pointer >= 0 ? pointer : direction === 1 ? 1.25 - 1.5 * t : 1.5 * t - .25
      const pulse = Math.sin(Math.PI * t)
      const steps = Math.ceil(width / 5)
      ctx.clearRect(0, 0, width, height)
      ctx.strokeStyle = ctx.fillStyle = "#fff"
      ctx.font = "11px monospace"
      ctx.lineWidth = 1.2

      for (let row = 0; row < 26; row++) {
        const depth = row / 25
        ctx.globalAlpha = .45 + depth * .55
        ctx.setLineDash(row % 5 === 0 ? [2, 4] : [])
        ctx.beginPath()
        for (let i = 0; i <= steps; i++) {
          const x = i / steps
          const u = (x - .5) * Math.min(1, width / 950)
          const distance = x - center
          const wave = Math.cos(13 * u - 2.7 * depth) * .16 + Math.sin(20 * u + 3 * depth) * .07
          const kick = pulse * Math.exp(-36 * distance ** 2) * Math.sin(19 * distance + depth * 4 - t * 6)
          const y = (.65 + .17 * (depth - .5) + wave + .16 * kick) * height
          ctx.lineTo(x * width, y)
          if (row % 8 === 0 && i % 31 === (row * 3) % 31) {
            ctx.fillText(["+", ">", "_", "/"][row / 8]!, x * width, y - 5)
          }
        }
        ctx.stroke()
      }
      if (t < 1) frame = requestAnimationFrame(paint)
    }

    function resize() {
      const ratio = window.devicePixelRatio
      width = el.clientWidth
      height = el.clientHeight
      el.width = width * ratio
      el.height = height * ratio
      ctx.scale(ratio, ratio)
      paint(performance.now())
    }

    function ripple(event: PointerEvent) {
      if (reduced.matches || event.pointerType !== "mouse") return
      pointer = event.offsetX / width
      start = performance.now()
      paint(start)
    }

    const observer = new ResizeObserver(resize)
    observer.observe(el)
    el.addEventListener("pointerenter", ripple)
    reduced.addEventListener("change", resize)
    return () => {
      observer.disconnect()
      cancelAnimationFrame(frame)
      el.removeEventListener("pointerenter", ripple)
      reduced.removeEventListener("change", resize)
    }
  }, [phase, run])

  return <canvas ref={canvas} className="signal" aria-hidden="true" />
}
