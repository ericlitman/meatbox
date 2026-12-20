import * as T from 'three'
import type { createCharacter } from './character'
import { emitCue } from './cues'

type Mode = 'room' | 'enteringPov' | 'firstPerson' | 'exitingPov'
const { lerp, smoothstep, clamp } = T.MathUtils

export function createPointOfView(
  canvas: HTMLCanvasElement,
  room: T.PerspectiveCamera,
  worker: ReturnType<typeof createCharacter>,
  motion: MediaQueryList,
  render: () => void,
) {
  const { head, left, right } = worker
  const camera = room.clone()
  const ray = new T.Raycaster()
  const hit = new T.Sphere(new T.Vector3(), 0.24)
  const bridge = new T.Vector3()
  const shutter = document.createElement('div')
  shutter.className = 'eyelids'
  document.body.append(shutter)
  let mode: Mode = 'room'
  let age = 0
  let clicks = 0
  let last = 0

  function enterFirstPerson() {
    if (mode !== 'room') return
    clicks = age = 0
    document.body.classList.add('pov-active')
    mode = motion.matches ? 'firstPerson' : 'enteringPov'
    if (motion.matches) render()
    else emitCue('povWhoosh')
  }

  function exitFirstPerson() {
    if (mode !== 'firstPerson') return
    clicks = age = 0
    mode = motion.matches ? 'room' : 'exitingPov'
    document.body.classList.remove('pov-active')
    if (motion.matches) render()
    else emitCue('povWhoosh')
  }

  function update(dt: number) {
    age += dt
    if (mode === 'enteringPov' && age >= 0.9 - 1e-9) {
      mode = 'firstPerson'
      age = 0
      emitCue('povStartle')
    }
    if (mode === 'exitingPov' && age >= 0.75 - 1e-9) mode = 'room'
  }

  function getBlinkClosure() {
    const l = clamp((left.lid.rotation.x - 0.159) / 1.31, 0, 1)
    const r = clamp((right.lid.rotation.x - 0.126) / 1.31, 0, 1)
    return (l + r) / 2
  }

  function blink(amount: number) {
    shutter.hidden = amount <= 0
    if (amount > 0) shutter.style.setProperty('--closure', String(amount))
  }

  function draw() {
    if (motion.matches && mode === 'enteringPov') mode = 'firstPerson'
    if (motion.matches && mode === 'exitingPov') mode = 'room'
    const first = mode === 'firstPerson'
    head.visible = !first
    camera.copy(room)
    if (mode === 'room') {
      blink(0)
      return
    }
    head.updateWorldMatrix(true, false)
    worker.bridge.getWorldPosition(bridge)
    camera.near = 0.04
    if (first) {
      camera.position.copy(bridge)
      head.getWorldQuaternion(camera.quaternion)
      camera.rotateY(Math.PI)
      const pupil = left.pupil.position
      const focus = motion.matches ? 1 : smoothstep(age, 2.65, 3.25)
      const seated = 1 - smoothstep(worker.pelvis.position.y, 0.55, 0.8)
      const down = camera.getWorldDirection(new T.Vector3()).y
      const reading = smoothstep(-down, 0.04, 0.29) * (1 - smoothstep(-down, 0.55, 0.98))
      camera.rotateX(pupil.y * 5.2 - 0.75 * reading * seated * focus)
      camera.rotateY(pupil.x * 5.1)
      camera.clearViewOffset()
      camera.fov = 64
      blink(Math.max(getBlinkClosure(), motion.matches ? 0 : 1 - smoothstep(age, 0, 0.123)))
    } else {
      const t = mode === 'enteringPov' ? age / 0.9 : 1 - age / 0.75
      const travel = t ** 1.54
      const aim = smoothstep(t, 0, 0.78)
      camera.position.lerp(bridge, travel * 0.966)
      camera.position.y += 0.14 * Math.sin(travel * Math.PI)
      camera.lookAt(bridge)
      camera.quaternion.slerp(room.quaternion, 1 - aim)
      const view = room.view!
      camera.setViewOffset(
        view.fullWidth, view.fullHeight,
        view.offsetX * (1 - aim), view.offsetY * (1 - aim), view.width, view.height,
      )
      camera.fov = lerp(room.fov, 64, t ** 4)
      blink(smoothstep(t, 0.87, 0.975))
    }
    camera.updateProjectionMatrix()
  }

  function onHead(event: MouseEvent) {
    const rect = canvas.getBoundingClientRect()
    const u = (event.clientX - rect.left) / rect.width
    const v = (event.clientY - rect.top) / rect.height
    ray.setFromCamera(new T.Vector2(2 * u - 1, 1 - 2 * v), camera)
    head.getWorldPosition(hit.center)
    return ray.ray.intersectsSphere(hit)
  }

  canvas.addEventListener('click', (event) => {
    if (mode !== 'room' && mode !== 'firstPerson') return
    if (mode === 'room' && !onHead(event)) {
      clicks = 0
      return
    }
    clicks = event.timeStamp - last <= 550 ? clicks + 1 : 1
    last = event.timeStamp
    if (clicks === 2) {
      if (mode === 'room') enterFirstPerson()
      else exitFirstPerson()
    }
  })
  window.addEventListener('keydown', (event) => {
    if (event.repeat) return
    if (event.key === 'Escape') exitFirstPerson()
    if (event.key === 'Enter' && event.target === canvas) {
      if (mode === 'room') enterFirstPerson()
      else exitFirstPerson()
    }
  })
  return {
    camera,
    update,
    draw,
    enterFirstPerson,
    exitFirstPerson,
    getBlinkClosure,
    getCameraMode: () => mode,
    startleAge: () => mode === 'firstPerson' && !motion.matches ? age : Infinity,
  }
}
