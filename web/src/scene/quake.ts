import * as T from 'three'
import type { createBehaviors } from './behaviors'
import { createBrace, stampAtRest } from './brace'
import type { createCharacter } from './character'
import type { createDesk } from './desk'
import { material, oval } from './model'
import type { createPaperFeed } from './paper'
import type { createProps } from './props'
import type { Pose } from './ritual'
import { rollingBall } from './rollingBall'
import { createSound, spring } from './spring'

type Props = ReturnType<typeof createProps>

const { randFloat, randFloatSpread, smoothstep } = T.MathUtils
const { sin, cos, tanh, sign } = Math
const gravity = 9.81
const strongest = 26
const shoveLasts = 0.1
const hardKnock = 9

function sloshing({ jug, fill, surface }: Props) {
  const air = material(0xd4f1ff, {
    transparent: true,
    opacity: 0.72,
    roughness: 0.05,
    depthWrite: false,
  })
  const bubbles = Array.from({ length: 7 }, () => {
    const bubble = oval(jug, air, [0, 0, 0], [0, 0, 0])
    bubble.renderOrder = 2
    bubble.castShadow = bubble.visible = false
    return { bubble, age: Infinity, size: 0, x: 0, z: 0 }
  })
  const parts = [fill, surface].map((part) => {
    const vertices = part.geometry.attributes.position as T.BufferAttribute
    return { part, vertices, rest: vertices.clone() }
  })
  const wave = { x: spring(10.4, 0.05), z: spring(10.4, 0.05) }
  const rock = { x: spring(23, 0.09), z: spring(23, 0.09) }
  const steepest = 0.6
  function slope() {
    const height = Math.hypot(wave.x.value(), wave.z.value())
    const kept = height ? (steepest * tanh(height / steepest)) / height : 1
    return { dx: wave.x.value() * kept, dz: wave.z.value() * kept, spilling: 1 - kept }
  }

  return {
    gurgle() {
      for (const slot of bubbles.slice(0, T.MathUtils.randInt(3, bubbles.length))) {
        if (slot.age < 1.2) continue
        const angle = randFloat(0, 2 * Math.PI)
        const radius = randFloat(0.03, 0.12)
        slot.x = radius * sin(angle)
        slot.z = radius * cos(angle)
        slot.size = randFloat(0.008, 0.019)
        slot.age = -randFloat(0, 0.9)
      }
    },
    update(dt: number, ax: number, az: number) {
      wave.x.update(-ax / gravity, dt)
      wave.z.update(-az / gravity, dt)
      const breaking = 14 * slope().spilling * dt
      wave.x.kick(-breaking * wave.x.velocity())
      wave.z.kick(-breaking * wave.z.velocity())
      rock.x.update(-ax * 0.0017, dt)
      rock.z.update(-az * 0.0017, dt)
      for (const slot of bubbles) slot.age += dt
    },
    draw() {
      jug.rotation.set(rock.z.value(), 0, -rock.x.value())
      const { dx, dz } = slope()
      for (const { part, vertices, rest } of parts) {
        for (let i = 0; i < rest.count; i++) {
          const y = rest.getY(i)
          if (part === fill && y < 0) continue
          vertices.setY(i, y + dx * rest.getX(i) + dz * rest.getZ(i))
        }
        vertices.needsUpdate = true
      }
      for (const { bubble, age, size, x, z } of bubbles) {
        const y = 0.09 + 0.36 * age
        const top = 0.345 + dx * x + dz * z
        bubble.visible = age > 0 && y < top
        bubble.position.set(x + 0.008 * sin(age * 17 + x * 90), y, z)
        bubble.scale.setScalar(size * smoothstep(age, 0, 0.1))
      }
    },
  }
}

function hanging(frame: T.Group, knock: () => void) {
  const nail = 0.37
  const { x, y } = frame.position
  const swing = spring(4, 0.13)
  const grab = 0.016
  const crookedest = 0.19
  let crooked = 0
  let side = 0
  return {
    update(dt: number, ax: number) {
      swing.update(crooked, dt)
      swing.kick(-0.36 * ax * dt)
      const slip = swing.value() - crooked
      if (Math.abs(slip) < grab) return
      side ||= sign(slip)
      if (sign(slip) !== side) return
      const purchase = 1 - Math.abs(crooked) / crookedest
      crooked += side * (Math.abs(slip) - grab) * 3.4 * purchase * dt
      if (Math.abs(slip) > 0.045) knock()
    },
    draw() {
      const angle = 0.3 * tanh(swing.value() / 0.3)
      frame.rotation.z = angle
      frame.position.x = x + nail * sin(angle)
      frame.position.y = y + nail * (1 - cos(angle))
    },
  }
}

function rattling({ stampRoot, press }: ReturnType<typeof createDesk>, land: () => void) {
  const twist = spring(19, 0.22)
  let height = 0
  let speed = 0
  return {
    update(dt: number, strength: number) {
      twist.update(0, dt)
      if (!height && strength > hardKnock) {
        speed = randFloat(0.18, 0.018 * strength + 0.06)
        twist.kick(randFloatSpread(0.16 * strength))
      }
      if (!height && !speed) return
      height += speed * dt
      speed -= gravity * dt
      if (height > 0) return
      height = speed = 0
      land()
    },
    draw(pose: Pose) {
      if (!stampAtRest(pose)) return
      stampRoot.position.y += height
      stampRoot.rotation.y += twist.value()
      press(0)
    },
  }
}

export function createQuake(
  camera: T.Camera,
  worker: ReturnType<typeof createCharacter>,
  desk: ReturnType<typeof createDesk>,
  props: Props,
  papers: ReturnType<typeof createPaperFeed>,
  director: ReturnType<typeof createBehaviors>,
  pose: Pose,
) {
  const push = { x: 0, z: 0 }
  let left = 0
  let room: ReturnType<typeof loosen> | undefined

  function loosen() {
    const sound = createSound()
    const water = sloshing(props)
    const poster = hanging(props.frame, () => sound.play('frameNudge', 0.55))
    const stamp = rattling(desk, () => sound.play('deskStampHit', 1.3))
    const shiver = spring(41, 0.06)
    const brace = createBrace(worker, camera, pose, sound.play)
    const balls = rollingBall(props, () => sound.play('paperKick', 0.45))
    return {
      brace,
      update(dt: number, x: number, z: number) {
        const strength = Math.hypot(x, z)
        const slip = strength > 4 ? 1 - 4 / strength : 0
        const active = director.active()
        sound.update(dt)
        water.update(dt, x, z)
        if (strength > hardKnock) {
          water.gurgle()
          sound.play('coolerGlug', 2.2)
        }
        poster.update(dt, x)
        shiver.update((x + 0.6 * z) * 0.0011, dt)
        stamp.update(dt, strength)
        if (slip) {
          const creep = -0.006 * slip * dt
          papers.jostle(creep * x, creep * z, -8 * creep * x)
        }
        brace.update(dt, x, z, active === null || active === 'cameraStare')
        balls.update(dt, x, z, director.litter, brace.chair())
      },
      draw() {
        water.draw()
        poster.draw()
        props.clock.rotation.z = shiver.value()
        stamp.draw(pose)
        brace.draw()
      },
    }
  }

  return {
    /**
     * Sets the room's acceleration in m/s², x right and z toward the viewer.
     * It lasts until the next call, or for 0.1 s.
     */
    shove(ax: number, az: number) {
      if (!Number.isFinite(ax + az)) return
      const strength = Math.hypot(ax, az)
      const scale = strength > strongest ? strongest / strength : 1
      push.x = ax * scale
      push.z = az * scale
      left = shoveLasts
      if (strength) room ??= loosen()
    },
    update(dt: number) {
      left -= dt
      if (left < 0) push.x = push.z = 0
      room?.update(dt, push.x, push.z)
    },
    draw: () => room?.draw(),
    seat: () => room?.brace.seat() ?? pose,
    interrupts: () => !!room?.brace.holding() && director.active() !== 'cameraStare',
  }
}
