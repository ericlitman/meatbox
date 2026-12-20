import * as T from 'three'
import { emitCue } from './cues'
import { contact, cylinder, joint, material, mesh, oval, sculpt, type Point } from './model'
import { crumpledCup, type createProps } from './props'

const { smoothstep, randFloat } = T.MathUtils

export function createWater(scene: T.Scene, props: ReturnType<typeof createProps>) {
  const { unit, coldTap } = props
  const paper = material(0xfffefa, { side: T.DoubleSide })
  const water = material(0x47ade5, {
    transparent: true,
    opacity: 0.83,
    roughness: 0.08,
    depthWrite: false,
    emissive: 0x064474,
  })
  const cup = joint(scene, 'paperCup')
  cup.visible = false
  const shell = paper.clone()
  shell.transparent = true
  shell.opacity = 0.79
  shell.depthWrite = false
  const wall = sculpt(cup, shell, [
    [-0.05, 0, 0],
    [-0.05, 0.032, 0.032],
    [0.047, 0.047, 0.047],
    [0.048, 0.05, 0.05],
    [0.054, 0.05, 0.05],
    [0.055, 0.045, 0.045],
  ])
  wall.renderOrder = 1
  const level = cylinder(cup, water, [0, 0, 0], 0.044, 0.09, 0.031)
  const stream = cylinder(unit, water, [0.076, 0.641, 0.218], 0.0085, 0.12, 0.006)
  const air = material(0xc2edff, {
    transparent: true,
    opacity: 0.66,
    roughness: 0.05,
    depthWrite: false,
  })
  const bubbles = [0.018, 0.024, 0.014].map((size) => {
    const bubble = oval(unit, air, [0, 0, 0], [size, size, size])
    bubble.renderOrder = 2
    return bubble
  })
  const drops = Array.from({ length: 29 }, (_, i) => {
    const angle = i * 2.4
    const speed = randFloat(0.33, 1.06)
    const radius = randFloat(0.006, 0.014)
    const bead = oval(scene, water, [0, 0, 0], [radius, radius, radius])
    bead.visible = false
    const velocity = new T.Vector3(
      Math.sin(angle) * speed,
      randFloat(-1.8, 1.92),
      Math.cos(angle) * speed,
    )
    return { bead, radius, velocity }
  })
  const wet = material(0x334859, { transparent: true, depthWrite: false, roughness: 0.11 })
  const puddle = joint(scene, 'puddle')
  const edges = new T.Shape()
  for (let i = 0; i <= 72; i++) {
    const a = (i * Math.PI) / 36
    const radius = 0.32 + 0.034 * Math.sin(a * 5) + 0.022 * Math.cos(a * 9)
    const x = radius * Math.sin(a)
    const z = 0.77 * radius * Math.cos(a)
    if (i === 0) edges.moveTo(x, z)
    else edges.lineTo(x, z)
  }
  const pool = mesh(puddle, new T.ShapeGeometry(edges), wet, [0, 0.001, 0])
  pool.rotation.x = -Math.PI / 2
  pool.castShadow = false
  const glint = new T.MeshBasicMaterial({ color: 0xc7e4ee, transparent: true, depthWrite: false })
  for (const [x, z, size] of [
    [0.13, -0.12, 0.076],
    [0.045, -0.095, 0.029],
    [-0.13, 0.126, 0.047],
  ]) {
    const shine = oval(puddle, glint, [x, 0.002, z], [size, 0.0006, 0.007])
    shine.castShadow = false
    shine.renderOrder = 1
  }
  wet.opacity = 0
  let spillAge = Infinity
  const origin = new T.Vector3()
  function spill(position: Point) {
    origin.set(...position)
    spillAge = 0
    puddle.position.set(origin.x, 0, origin.z)
    emitCue('waterSplash')
  }

  function createBall() {
    const ball = mesh(scene, crumpledCup(randFloat(0, 6)), paper, [0, 0, 0])
    ball.visible = false
    const shadow = contact(scene, [0, 0.003, 0], 0.2, 0.166, 0)
    return { ball, shadow }
  }

  const starters = [
    [-0.38, 0.38, 1],
    [-0.17, 0.57, 2.6],
    [0.18, 0.36, 0.6],
    [0.37, 0.24, 2],
    [0.27, 0.75, 4.6],
  ]
  const ivory = material(0xdadcd9)
  const litter = starters.map(([dx, dz, angle]) => {
    const x = unit.position.x + dx
    const z = unit.position.z + dz
    const ball = mesh(scene, crumpledCup(angle), ivory, [x, 0.039, z])
    ball.rotation.y = angle
    return { ball, shadow: contact(scene, [x, 0.003, z], 0.21, 0.16, 0.8) }
  })
  const collected: typeof litter = []

  function collect(cup: (typeof litter)[number]) {
    const index = litter.indexOf(cup)
    if (index < 0) return
    litter.splice(index, 1)
    cup.ball.visible = false
    cup.shadow.material.opacity = 0
    collected.push(cup)
  }

  let current = createBall()
  let retired: ReturnType<typeof createBall> | undefined
  let retiring = 0
  const start = new T.Vector3()
  const end = new T.Vector3()
  let flight = Infinity
  let landed = false
  let visits = 0
  function release(point: Point) {
    flight = 0
    current.ball.scale.setScalar(1)
    landed = false
    start.set(...point)
    const angle = visits++ * 2.4
    const drift = 0.074 * Math.sqrt(1 + (visits % 40))
    end.set(start.x + Math.sin(angle) * drift, 0.04, start.z + Math.cos(angle) * drift)
    end.z = Math.max(unit.position.z + 0.31, end.z)
  }

  function update(dt: number) {
    spillAge += dt
    if (spillAge < 1) {
      for (const { bead, radius, velocity } of drops) {
        bead.position.copy(origin).addScaledVector(velocity, spillAge)
        bead.position.y -= 4.905 * spillAge ** 2
        bead.visible = bead.position.y > 0
        bead.scale.y = radius * (1.35 + spillAge * 4)
        bead.rotation.z = -Math.atan2(velocity.x, velocity.y - 9.81 * spillAge)
      }
      puddle.scale.setScalar(smoothstep(spillAge, 0.29, 0.57))
    }
    wet.opacity = 0.39 * smoothstep(spillAge, 0.29, 0.45) * (1 - smoothstep(spillAge, 4, 29))
    glint.opacity = wet.opacity * 0.9
    puddle.visible = wet.opacity > 0
    if (retired) {
      retiring += dt
      const scale = 1 - smoothstep(retiring, 0, 0.76)
      retired.ball.scale.setScalar(scale)
      retired.ball.position.y = 0.04 * scale
      retired.shadow.material.opacity = scale * 0.78
    }
    if (flight === Infinity) return
    flight += dt
    const { ball, shadow } = current
    const fall = Math.sqrt((2 * (start.y - end.y)) / 9.81)
    const bounce = flight - fall
    ball.visible = true
    ball.position.lerpVectors(start, end, smoothstep(flight, 0, fall + 0.175))
    ball.position.y = Math.max(end.y, start.y - 4.905 * flight ** 2)
    if (bounce >= 0) {
      if (!landed) emitCue('cupDrop')
      landed = true
      ball.position.y += Math.max(0, bounce * (0.88 - 4.905 * bounce))
    }
    ball.rotation.set(flight * 5.2, flight * 11, flight * 4.5)
    shadow.position.set(ball.position.x, 0.003, ball.position.z)
    shadow.material.opacity = 0.78 * Math.exp(-8 * (ball.position.y - end.y))
    if (bounce > 0.18) {
      flight = Infinity
      landed = false
      litter.push(current)
      current = retired ?? collected.pop() ?? createBall()
      current.ball.visible = false
      current.ball.scale.setScalar(1)
      retired = litter.length > 45 ? litter.shift() : undefined
      retiring = 0
    }
  }

  function draw(
    position: T.Vector3,
    tilt: number,
    fill: number,
    flowing: number,
    crush: number,
    held: boolean,
  ) {
    coldTap.rotation.x = flowing > 0 ? 0.39 : 0
    stream.visible = flowing > 0
    level.visible = fill > 0
    const radius = (0.031 + 0.013 * fill) / 0.044
    level.scale.set(radius, fill, radius)
    level.position.y = -0.046 + fill * 0.045
    bubbles.forEach((bubble, i) => {
      const t = (flowing * 1.52 + i * 0.347) % 1
      bubble.visible = flowing > 0
      bubble.position.set(0.061 * Math.sin(9 * t + i * 4) + 0.054, 1.091 + t * 0.233, 0.089)
    })
    cup.visible = held && crush < 0.68
    cup.position.copy(position)
    cup.rotation.z = tilt
    cup.scale.set(1 - crush * 0.58, 1 - crush * 0.77, 1 + crush * 0.12)
    if (flight !== Infinity) return
    current.ball.visible = held && crush >= 0.37
    current.ball.position.copy(position)
    current.ball.scale.setScalar(smoothstep(crush, 0.37, 0.86))
    current.ball.rotation.set(crush * 1.5, crush * 0.48, crush * 0.22)
  }
  return {
    update,
    draw,
    litter,
    collect,
    tube: new T.Vector3(unit.position.x + 0.274, 0.489, unit.position.z + 0.07),
    tap: new T.Vector3(unit.position.x + 0.076, 0.544, unit.position.z + 0.218),
    spill,
    release,
    count: () => Math.min(45, litter.length + Number(landed)),
    opacity: () => wet.opacity,
  }
}
