import type { Phase } from "./Terminal"

const eyes = {
  pending: "M6 7h2v3H6zm6 0h2v3h-2z",
  running: "M5 7h2v1h1v1H7v1H5V9h1V8H5zm5 2h4v1h-4z",
  passed: "M5 9V8h1V7h2v1h1v1H8V8H6v1zm6 0V8h1V7h2v1h1v1h-1V8h-2v1z",
  rejected: "M5 9h4v1H5zm6 0h4v1h-4z",
  undone: "M5 7h2v3H5zm6 0h2v3h-2z",
}

export function PixelAgent({ phase }: { phase: Phase }) {
  return (
    <svg className="pixel-agent" data-phase={phase} viewBox="0 0 20 15" fill="currentColor"
      shapeRendering="crispEdges" aria-hidden="true">
      <g className="agent-head">
        <path d="M9 0h2v2H9zm0 2h1v2H9zM4 3h12v1h2v3h1v3h-1v2H2v-2H1V7h1V4h2z" />
        <path className="agent-eyes" d={eyes[phase]} />
      </g>
      <path d="M3 11h4v3H3zm10 0h4v3h-4z" stroke="var(--bg)" strokeWidth=".6" />
    </svg>
  )
}
