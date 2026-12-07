import { useEffect, useState } from "react"

const SPINNER = ["⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏"]

/**
 * Spinner frame owned by the component that shows it, so each tick re-renders
 * only that component instead of the whole App and timeline.
 */
export function useSpinnerChar(active: boolean): string {
  const [frame, setFrame] = useState(0)
  useEffect(() => {
    if (!active) return
    const timer = setInterval(() => setFrame((prev) => (prev + 1) % SPINNER.length), 90)
    return () => clearInterval(timer)
  }, [active])
  return SPINNER[frame]!
}
