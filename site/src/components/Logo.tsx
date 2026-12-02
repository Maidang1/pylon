/**
 * The pylon mark: a transmission tower on a rounded tile. Same geometry as
 * public/favicon.svg; here the colors follow the theme tokens and the lines
 * draw in once on load (see .logo in styles.css).
 */
const TOWER = [
  "M16 4.5 14 15.5 10.2 27.5", // left leg: narrow body, splayed base
  "M16 4.5 18 15.5 21.8 27.5", // right leg
  "M6.5 9.5h19", // upper crossarm
  "M8.5 15.5h15", // lower crossarm
  "M14 15.5 20 21.6M18 15.5 12 21.6", // lattice brace
  "M12 21.6h8", // lattice tie
  "M6.5 9.5v2.8M25.5 9.5v2.8M8.5 15.5v2.8M23.5 15.5v2.8", // insulators
]

export function PylonMark({ size = 28 }: { size?: number }) {
  return (
    <svg className="logo" viewBox="0 0 32 32" width={size} height={size} aria-hidden="true">
      <rect className="logo-tile" width="32" height="32" rx="8" />
      {TOWER.map((d, i) => (
        <path key={d} className="logo-line" d={d} pathLength={1} style={{ animationDelay: `${120 + i * 70}ms` }} />
      ))}
    </svg>
  )
}
