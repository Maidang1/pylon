import { Arrows, Figure } from "../components/Blog"

export function Box({ x, y, width, name, detail, active = false }: {
  x: number; y: number; width: number; name: string; detail: string; active?: boolean
}) {
  return <g transform={`translate(${x} ${y})`}>
    <rect width={width} height="62" rx="5" className={active ? "d-box-accent" : "d-module"} />
    <text x={width / 2} y="25" textAnchor="middle" className="d-text-strong">{name}</text>
    <text x={width / 2} y="47" textAnchor="middle" className="d-label-muted">{detail}</text>
  </g>
}

// Each arrow is a message. Its ends fall on the lifelines of sender and receiver.
export function Sequence({ id, n, lanes, steps, caption }: {
  id: string; n: number; lanes: [string, string, string]
  steps: [from: number, to: number, message: string][]
  caption: string
}) {
  const x = [96, 356, 616]
  const height = 64 + steps.length * 56
  return <Figure n={n} width={712} height={height} label={caption} caption={caption}>
    <Arrows id={id} />
    {lanes.map((lane, i) => <g key={lane}>
      <rect x={x[i]! - 87} y="10" width="174" height="32" rx="4" className="d-module" />
      <text x={x[i]} y="31" textAnchor="middle" className="d-text-strong">{lane}</text>
      <path d={`M${x[i]} 42 V${height - 10}`} className="d-line-muted d-dash" />
    </g>)}
    {steps.map(([from, to, label], i) => {
      const y = 83 + i * 56
      const start = x[from]!, end = x[to]!
      return <g key={label}>
        <path d={`M${start} ${y} H${end}`} className="d-line" markerEnd={`url(#${id}-ink)`} />
        <circle cx={start} cy={y} r="3" className="d-head-ink" />
        <text x={(start + end) / 2} y={y - 9} textAnchor="middle" className="d-label">{label}</text>
      </g>
    })}
  </Figure>
}
