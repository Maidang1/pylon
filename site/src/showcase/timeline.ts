import { gsap } from "gsap"

export const initialPose = { yaw: -0.3, pitch: 0.12, roll: -0.035, zoom: 1.01, lift: 0, split: 0, depth: 1, panels: 0 }
export const poseKeys = Object.keys(initialPose) as (keyof typeof initialPose)[]

// GSAP adds bookkeeping to its target. Only interpolate the numeric pose fields.
export function createTimeline() {
  const pose = { ...initialPose }
  const timeline = gsap.timeline({ paused: true, defaults: { ease: "power2.inOut" } })
  function move(start: number, duration: number, values: Partial<typeof pose>) {
    timeline.to(pose, { ...values, duration }, start)
  }
  move(0, 1.6, { yaw: -0.22, pitch: 0.08, zoom: 1, roll: -0.018, depth: 0.8 })
  move(2.5, 1.8, { yaw: 0.045, pitch: -0.065, roll: 0, lift: 12, zoom: 1.07, depth: 0.32 })
  move(5.6, 2.3, { yaw: 0.23, pitch: 0.04, lift: 0, zoom: 0.96, depth: 1 })
  move(7.5, 1.3, { split: 1 })
  move(8, 0.75, { panels: 1 })
  move(8, 3.9, { yaw: 0.09, pitch: -0.055, zoom: 1.01, depth: 0.5 })
  move(12, 1.5, { yaw: 0.29, pitch: 0.08, zoom: 0.94, depth: 0.9 })
  move(12.5, 0.5, { panels: 0 })
  move(13, 0.65, { panels: 1 })
  move(14, 2.9, { yaw: 0.12, pitch: 0.02, zoom: 1 })
  move(17.35, 0.65, { panels: 0 })
  move(17.2, 1.4, { split: 0, yaw: -0.075, pitch: -0.04, zoom: 1.06, depth: 0.26 })
  move(20.5, 1.3, { yaw: 0, pitch: 0, zoom: 1.02 })
  move(22.4, 1.5, { yaw: 0.38, pitch: 0.06, split: 1, depth: 1.35, zoom: 0.93 })
  move(23, 0.75, { panels: 1 })
  move(24.3, 0.8, { depth: 0.42, yaw: 0.12, zoom: 1 })
  move(26.3, 0.95, { depth: 1.2, yaw: 0.29, zoom: 0.96 })
  move(27.4, 0.6, { panels: 0 })
  move(27.5, 1.5, { split: 0, yaw: 0, pitch: 0, depth: 0.15, zoom: 0.94 })
  move(30.7, 1.3, initialPose)
  return { timeline, pose }
}
