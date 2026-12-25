import { createBehaviors, type Behavior, type Options } from './behaviors'
import * as T from 'three'
import { emitCue, onCue } from './cues'
import type { createSoundscape } from './soundscape'
import { createClock } from './clock'
import { createPaperFeed } from './paper'
import { createPerformance } from './performance'
import { createRitual } from './ritual'
import { createCharacter } from './character'
import { createDesk } from './desk'
import { createProps } from './props'
import { createPointOfView } from './pointOfView'
import { createQuake } from './quake'
import { createRoom } from './room'

type Soundscape = ReturnType<typeof createSoundscape>
type Behaviors = ReturnType<typeof createBehaviors>

export type Office = {
  scene: T.Scene
  renderer: T.WebGLRenderer
  worker: ReturnType<typeof createCharacter>
  desk: T.Group
  staring(): boolean
  triggerVisitor: Behaviors['triggerVisitor']
}
export type Panel = {
  frame(camera: T.PerspectiveCamera): void
  update(dt: number): void
  draw(time: number): void
  lightsOn(): void
}

declare global {
  interface Window {
    __meatbox?: {
      getCameraMode: ReturnType<typeof createPointOfView>['getCameraMode']
      getBlinkClosure(): number
      enterFirstPerson(): void
      exitFirstPerson(): void
      triggerBulbOutage(): void
      getBulbState: ReturnType<typeof createRoom>['fixture']['getBulbState']
      getAudioState: Soundscape['getState']
      getSpeechLevel(): number
      setSpeechLevel(level: number | null): void
      testCue: typeof emitCue
      getState(): {
        phase: string
        behavior: Behavior | null
        queueCount: number
        stackCount: number
        clockMinute: number
        clockSecond: number
        elapsed: number
      }
      triggerBehavior(kind: Behavior, options?: Options): void
      getTrashState: ReturnType<typeof createBehaviors>['getTrashState']
      triggerVisitor: ReturnType<typeof createBehaviors>['triggerVisitor']
      getVisitorState: ReturnType<typeof createBehaviors>['getVisitorState']
      getCupCount(): number
      getStampCounts: ReturnType<typeof createBehaviors>['getStampCounts']
      getForeheadMarkOpacity(): number
      getPuddleOpacity(): number
      spawnPapers(count: number): void
      setClock(minute: 19 | 20, second: number): void
      shove(ax: number, az: number): void
      advance(seconds: number): void
      resume(): void
    }
  }
}

export function createScene(
  canvas: HTMLCanvasElement,
  audio: Soundscape,
  createPanel?: (office: Office) => Panel,
) {
  const renderer = new T.WebGLRenderer({ canvas, antialias: true })
  renderer.shadowMap.enabled = true
  renderer.shadowMap.type = T.PCFSoftShadowMap
  renderer.toneMapping = T.ACESFilmicToneMapping
  renderer.toneMappingExposure = 1
  const scene = new T.Scene()
  const camera = new T.PerspectiveCamera(30, 1, 0.05, 40)
  const { fixture, dim } = createRoom(scene)
  const props = createProps(scene)
  const desk = createDesk(scene)
  const worker = createCharacter(scene)

  const clock = createClock(props)
  const papers = createPaperFeed(desk.desk)
  const ritual = createRitual(desk, papers)
  const director = createBehaviors(
    scene, camera, worker, desk, props, papers, ritual, fixture, !!createPanel,
  )
  onCue((cue) => audio.play(cue, director.active()))
  const quake = createQuake(camera, worker, desk, props, papers, director, ritual.pose)
  const actor = createPerformance(worker, dim)
  const motion = matchMedia('(prefers-reduced-motion: reduce)')
  const pov = createPointOfView(canvas, camera, worker, motion, render)
  const panel = createPanel?.({
    scene,
    renderer,
    worker,
    desk: desk.desk,
    staring: () => director.active() === 'cameraStare',
    triggerVisitor: director.triggerVisitor,
  })
  const dt = 1 / 120
  let frames = 0
  let remainder = 0
  let manual = false
  let speechOverride: number | null = null
  const getSpeechLevel = () => (import.meta.env.DEV ? speechOverride : null) ?? audio.getSpeechLevel()

  function simulate(seconds: number) {
    remainder += seconds
    const steps = Math.floor((remainder + 1e-9) / dt)
    remainder -= steps * dt
    for (let i = 0; i < steps; i++) {
      frames++
      clock.update(dt)
      papers.update(dt, director.active() !== 'foreheadDesk' && (!panel || papers.roomForBurst()))
      const episode = director.schedule(dt, motion.matches)
      ritual.update(quake.interrupts() ? 0 : dt, episode, director.takeBreak)
      director.updateWreckage(dt)
      quake.update(dt)
      pov.update(dt)
      actor.update(frames * dt, ritual.phase())
      panel?.update(dt)
    }
  }

  function simulateUntil(phase: string) {
    while (ritual.phase() !== phase) simulate(dt)
  }

  function render() {
    ritual.draw()
    actor.draw(quake.seat(), frames * dt, ritual.phase(), motion.matches)
    worker.speak(getSpeechLevel())
    director.draw(frames * dt)
    quake.draw()
    actor.startle(pov.startleAge())
    pov.draw()
    panel?.draw(frames * dt)
    renderer.render(scene, pov.camera)
  }

  function resize() {
    const { clientWidth: width, clientHeight: height } = canvas
    const aspect = width / height
    const landscape = T.MathUtils.smoothstep(aspect, 0.73, 1.18)
    const center = T.MathUtils.lerp(0.438, 0.638, landscape)
    const horizon = T.MathUtils.lerp(0.509, 0.36, landscape)
    const maxFocal = T.MathUtils.lerp(1.34, 1.665, T.MathUtils.smoothstep(height, 320, 590))
    const focal = Math.min(
      T.MathUtils.lerp(1.13, maxFocal, landscape),
      aspect * T.MathUtils.lerp(1.69, 0.965, landscape),
    )
    camera.fov = T.MathUtils.radToDeg(2 * Math.atan(0.5 / focal))
    camera.aspect = aspect
    camera.setViewOffset(
      width,
      height,
      width * (0.5 - center),
      height * (0.5 - horizon),
      width,
      height,
    )
    camera.position.set(2.18, 1.56, 4.88)
    camera.lookAt(0, camera.position.y, 0)
    panel?.frame(camera)
    camera.updateProjectionMatrix()
    renderer.setPixelRatio(window.devicePixelRatio)
    renderer.setSize(width, height, false)
    render()
  }
  let previous = 0
  function play(now: number) {
    const elapsed = (now - previous) / 1000
    if (previous) simulate(Math.min(elapsed, 0.25))
    previous = now
    render()
  }
  function playback() {
    previous = 0
    if (panel && motion.matches) simulateUntil('eyeContact')
    const paused = (import.meta.env.DEV && manual) || document.hidden || motion.matches
    renderer.setAnimationLoop(paused ? null : play)
    if (paused) render()
  }
  if (import.meta.env.DEV) {
    window.__meatbox = {
      getCameraMode: pov.getCameraMode,
      getBlinkClosure: pov.getBlinkClosure,
      enterFirstPerson: pov.enterFirstPerson,
      exitFirstPerson: pov.exitFirstPerson,
      getBulbState: fixture.getBulbState,
      triggerBulbOutage: fixture.triggerBulbOutage,
      getAudioState: audio.getState,
      getSpeechLevel,
      setSpeechLevel(level) {
        speechOverride = level === null ? null : T.MathUtils.clamp(level, 0, 1)
        render()
      },
      testCue: emitCue,
      getState: () => ({
        phase: ritual.phase(),
        behavior: director.active(),
        elapsed: frames * dt,
        ...papers.state(),
        ...clock.state(),
      }),
      triggerBehavior: director.triggerBehavior,
      triggerVisitor: director.triggerVisitor,
      getVisitorState: director.getVisitorState,
      getTrashState: director.getTrashState,
      getCupCount: director.getCupCount,
      getPuddleOpacity: director.getPuddleOpacity,
      getStampCounts: director.getStampCounts,
      getForeheadMarkOpacity: director.getForeheadMarkOpacity,
      spawnPapers: papers.spawnPapers,
      setClock(minute, second) {
        clock.setClock(minute, second)
        render()
      },
      shove: quake.shove,
      advance(seconds) {
        if (!Number.isFinite(seconds) || seconds < 0) return
        manual = true
        simulate(seconds)
        playback()
      },
      resume() {
        manual = false
        playback()
      },
    }
  }
  if (panel) {
    simulateUntil('chairForward')
    simulateUntil('carryStamp')
    simulate(0.5)
  } else if (motion.matches) {
    simulate(1.78)
    clock.setClock(20, 48)
  }
  function followScale() {
    matchMedia(`(resolution: ${devicePixelRatio}dppx)`).addEventListener(
      'change',
      () => {
        resize()
        followScale()
      },
      { once: true },
    )
  }
  function start() {
    resize()
    followScale()
    playback()
    document.addEventListener('visibilitychange', playback)
    motion.addEventListener('change', playback)
    new ResizeObserver(resize).observe(canvas)
    canvas.addEventListener('webglcontextrestored', render)
  }
  if (panel) {
    void renderer.compileAsync(scene, camera).then(() => {
      panel.lightsOn()
      start()
    })
  } else start()
  return { scene, camera: pov.camera, worker, props, desk, render, shove: quake.shove }
}
