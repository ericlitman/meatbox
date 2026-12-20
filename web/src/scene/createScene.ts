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
import { createRoom } from './room'

type Soundscape = ReturnType<typeof createSoundscape>
type CameraView = 'default' | 'drawer' | 'deskCloseup' | 'faceCloseup'

declare global {
  interface Window {
    __meatbox: {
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
      advance(seconds: number): void
      resume(): void
      setCameraView(preset: CameraView): void
    }
  }
}

export function createScene(canvas: HTMLCanvasElement, audio: Soundscape) {
  const renderer = new T.WebGLRenderer({ canvas, antialias: true })
  renderer.shadowMap.enabled = true
  renderer.shadowMap.type = T.PCFSoftShadowMap
  renderer.toneMapping = T.ACESFilmicToneMapping
  renderer.toneMappingExposure = 1
  const scene = new T.Scene()
  const camera = new T.PerspectiveCamera(30, 1, 0.05, 40)
  let view: CameraView = 'default'
  const { fixture, dim } = createRoom(scene)
  const props = createProps(scene)
  const desk = createDesk(scene)
  const worker = createCharacter(scene)

  const clock = createClock(props)
  const papers = createPaperFeed(desk.desk)
  const ritual = createRitual(desk, papers)
  const director = createBehaviors(scene, camera, worker, desk, props, papers, ritual, fixture)
  onCue((cue) => audio.play(cue, director.active()))
  const actor = createPerformance(worker, dim)
  const motion = matchMedia('(prefers-reduced-motion: reduce)')
  const pov = createPointOfView(canvas, camera, worker, motion, render)
  const dt = 1 / 120
  let frames = 0
  let remainder = 0
  let manual = false
  let speechOverride: number | null = null
  const getSpeechLevel = () => speechOverride ?? audio.getSpeechLevel()

  function simulate(seconds: number) {
    remainder += seconds
    const steps = Math.floor((remainder + 1e-9) / dt)
    remainder -= steps * dt
    for (let i = 0; i < steps; i++) {
      frames++
      clock.update(dt)
      papers.update(dt, director.active() !== 'foreheadDesk')
      ritual.update(dt, director.schedule(dt, motion.matches), director.takeBreak)
      director.updateWreckage(dt)
      pov.update(dt)
      actor.update(frames * dt, ritual.phase())
    }
  }

  function render() {
    ritual.draw()
    actor.draw(ritual.pose, frames * dt, ritual.phase(), motion.matches)
    worker.speak(getSpeechLevel())
    director.draw(frames * dt)
    actor.startle(pov.startleAge())
    pov.draw()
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
    if (view === 'default') {
      camera.position.set(2.18, 1.56, 4.88)
      camera.lookAt(0, camera.position.y, 0)
    } else {
      camera.setViewOffset(width, height, -width * 0.129 * landscape, 0, width, height)
      camera.fov = 35
      if (view === 'faceCloseup') {
        camera.position.set(0.31, 1.285, 0.58)
        camera.lookAt(0, 1.166, -0.31)
      } else if (view === 'drawer') {
        camera.position.set(-1.53, 1.285, -1.25)
        camera.lookAt(-0.24, 0.749, -0.418)
      } else {
        camera.position.set(0.072, 1.48, 0.74)
        camera.lookAt(-0.146, 0.862, -0.066)
      }
    }
    camera.updateProjectionMatrix()
    renderer.setPixelRatio(Math.min(window.devicePixelRatio, 2))
    renderer.setSize(width, height, false)
    render()
  }
  let previous = 0
  function play(now: number) {
    if (previous) simulate((now - previous) / 1000)
    previous = now
    render()
  }
  function playback() {
    previous = 0
    const paused = manual || document.hidden || motion.matches
    renderer.setAnimationLoop(paused ? null : play)
    if (paused) render()
  }
  document.addEventListener('visibilitychange', playback)
  motion.addEventListener('change', playback)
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
    setCameraView(preset) {
      view = preset
      resize()
    },
  }
  if (motion.matches) {
    simulate(1.78)
    clock.setClock(20, 48)
  }
  resize()
  playback()
  const observer = new ResizeObserver(resize)
  observer.observe(canvas)
  canvas.addEventListener('webglcontextrestored', render)
  return { scene, camera: pov.camera, worker, props, desk, render }
}
