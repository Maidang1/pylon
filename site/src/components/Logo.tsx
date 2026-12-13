/** Reuse the favicon artwork with the current page's foreground color. */
export function PylonMark({ size = 28 }: { size?: number }) {
  return (
    <svg className="logo" viewBox="0 0 40 40" width={size} height={size} aria-hidden="true">
      <use href="./favicon.svg#pylon" />
    </svg>
  )
}
