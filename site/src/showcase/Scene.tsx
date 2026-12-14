import { useEffect, useLayoutEffect, useMemo, useRef, type RefObject } from "react"
import { Canvas, useFrame, useThree } from "@react-three/fiber"
import { createPortal } from "react-dom"
import { CSS3DObject, CSS3DRenderer } from "three/addons/renderers/CSS3DRenderer.js"
import { RoundedBoxGeometry } from "three/addons/geometries/RoundedBoxGeometry.js"
import { MathUtils, type Group } from "three"
import { createTimeline, initialPose, poseKeys } from "./timeline"
import { TerminalScreen } from "./TerminalScreen"
import { Layer, hasLayers } from "./Layers"
import type { Motion } from "./useShowcaseController"
import type { ScreenProps } from "./story"

type Props = {
  screen: ScreenProps
  motion: RefObject<Motion>
  reduced: boolean
  onReady: (ready: boolean) => void
}

function createProjection() {
  const renderer = new CSS3DRenderer()
  renderer.domElement.className = "show-projection"
  const face = () => new CSS3DObject(document.createElement("div"))
  return { renderer, terminal: face(), layers: [face(), face()] }
}

function Rig({ screen, motion, reduced, onReady, projection }: Props & { projection: ReturnType<typeof createProjection> }) {
  const { renderer, terminal, layers } = projection
  const { size, invalidate, gl } = useThree()
  const compact = size.width < 740
  const width = compact ? 364 : 784
  const height = compact ? 332 : 372
  const scene = useRef<Group>(null!)
  const plates = useRef<Group>(null!)
  const panels = useRef<Group>(null!)
  const playback = useRef<ReturnType<typeof createTimeline> | null>(null)
  const pose = useRef({ ...initialPose }).current
  const offsets = useRef({ x: 0, y: 0, spread: 0, focus: [0, 0] })
  const selected = screen.focus === null ? -1 : Number(screen.focus === "variables" || screen.focus === "tests")
  const plateGeometry = useMemo(() => new RoundedBoxGeometry(width + 10, height + 10, 12, 3, 5), [width, height])

  useEffect(() => () => plateGeometry.dispose(), [plateGeometry])

  useLayoutEffect(() => {
    terminal.element.style.width = width + "px"
    terminal.element.style.height = height + "px"
    renderer.setSize(size.width, size.height)
    gl.domElement.parentElement!.appendChild(renderer.domElement)
    return () => renderer.domElement.remove()
  }, [renderer, gl, size.width, size.height, terminal, width, height])

  useLayoutEffect(() => {
    const tl = createTimeline()
    playback.current = tl
    const current = motion.current
    current.invalidate = invalidate
    onReady(true)
    invalidate()
    return () => {
      delete current.invalidate
      tl.timeline.kill()
      if (playback.current === tl) playback.current = null
    }
  }, [invalidate, motion, onReady])

  useFrame(({ camera, scene: world }, delta) => {
    const active = playback.current
    if (!active) return
    const { timeline, pose: target } = active
    const m = motion.current
    timeline.time(m.time)
    const offset = offsets.current
    let moving = false
    function ease(value: number, target: number) {
      if (reduced || Math.abs(value - target) < 0.001) return target
      moving = true
      return MathUtils.damp(value, target, 12, Math.min(delta, 0.05))
    }
    for (const key of poseKeys) {
      pose[key] = m.transition ? ease(pose[key], target[key]) : target[key]
    }
    if (!moving) m.transition = false
    offset.x = ease(offset.x, m.pitch + m.pointerY)
    offset.y = ease(offset.y, m.yaw + m.pointerX)
    offset.spread = ease(offset.spread, m.spread)
    const fit = Math.min(size.width / (compact ? 410 : 995), size.height / (compact ? 410 : 500), 1.4)
    const split = pose.split
    const depth = pose.depth * (1 + offset.spread)
    // At zoom 1 a world unit is one CSS pixel before fitting the stage.
    camera.position.z = size.height / (2 * Math.tan(MathUtils.degToRad(16)) * pose.zoom)
    scene.current.scale.setScalar(fit)
    const base = plates.current
    base.rotation.set(pose.pitch + offset.x, pose.yaw * (compact ? 0.5 : 1) + offset.y, pose.roll)
    base.scale.setScalar(1 - split * (compact ? 0.23 : 0.16))
    base.position.set(compact ? 0 : -138 * split, (compact ? 74 * split : 0) + pose.lift - 10 * depth, 0)
    base.children.slice(0, 2).forEach((plate, i) => {
      const distance = depth * (2 - i)
      plate.position.set((compact ? -15 : -35) * distance, 25 * distance, -32 * distance - 12 * (2 - i))
    })

    panels.current.children.forEach((panel, i) => {
      const focus = offset.focus[i] = ease(offset.focus[i]!, Number(i === selected))
      const side = i === 0 ? 1 : -1
      const spread = pose.panels * (1 + offset.spread * 0.22)
      const x = compact ? -side * 91 : 105 + 180 * spread
      const y = compact ? -108 - 29 * spread : side * (46 + 52 * spread)
      panel.position.set(x * (1 - focus), y * (1 - focus), 34 + focus * 72)
      panel.rotation.set(offset.x * 0.5, (compact ? 0 : -0.2 + offset.y) * (1 - focus), 0)
      const scale = compact ? 0.56 : 1
      panel.scale.setScalar((scale + focus * (compact ? 0.39 : 0.38)) * pose.panels)
    })
    if (m.time < 4) {
      terminal.element.style.setProperty("--opening", String(MathUtils.smoothstep(m.time, 0.18, 0.95)))
    }
    renderer.render(world, camera)
    if (moving) invalidate()
  }, -1)

  return <>
    <ambientLight intensity={0.85} />
    <directionalLight position={[-400, 650, 450]} intensity={2.2} color="#deebff" />
    <directionalLight position={[500, -100, -50]} intensity={3} color="#739aff" />
    <group ref={scene}>
      <group ref={plates}>
        {["#384868", "#35415a", "#3b414e"].map((color, i) =>
          <group key={color}>
            <mesh geometry={plateGeometry} position={[0, 0, -7]}>
              <meshStandardMaterial color={color} metalness={0.42} roughness={0.32} />
            </mesh>
            {i < 2 && <mesh position={[0, 0, -0.8]}>
              <planeGeometry args={[width, height]} />
              <meshBasicMaterial color={i ? "#20283a" : "#182033"} />
            </mesh>}
          </group>)}
        <primitive object={terminal} />
      </group>
      <group ref={panels}>
        {layers.map(layer => <primitive key={layer.uuid} object={layer} />)}
      </group>
    </group>
  </>
}

export default function Scene(props: Props) {
  // The WebGL shell and DOM faces share one camera and one React owner.
  const projection = useMemo(createProjection, [])
  return <>
    {createPortal(<div className="pt-face"><TerminalScreen {...props.screen} /></div>, projection.terminal.element)}
    {hasLayers(props.screen) && projection.layers.map((layer, i) =>
      createPortal(<Layer index={i} {...props.screen} />, layer.element, layer.uuid))}
    <Canvas frameloop="demand" dpr={[1, window.innerWidth < 740 ? 1.25 : 1.75]}
      camera={{ fov: 32, near: 1, far: 5000, position: [0, 0, 900] }}
      gl={{ antialias: true, alpha: true }}>
      <Rig {...props} projection={projection} />
    </Canvas>
  </>
}
