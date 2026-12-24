import * as T from 'three'
import { createFluorescent } from './fluorescent'
import { box, joint, material, mesh, texture, type Point } from './model'

export const backWall = -3.1
const height = 2.9

function concrete(floor: boolean) {
  const size = 1024
  const map = texture(size, size, (ctx) => {
    let seed = 81
    function random() {
      seed = (Math.imul(seed, 1664525) + 1013904223) >>> 0
      return seed / 4294967296
    }
    const pixels = ctx.createImageData(size, size)
    for (let i = 0; i < pixels.data.length; i += 4) {
      const value = 190 + (random() - 0.5) * (floor ? 38 : 30)
      pixels.data.fill(value, i, i + 3)
      pixels.data[i + 3] = 255
    }
    ctx.putImageData(pixels, 0, 0)
    for (const frequency of [8, 32, 128, 256]) {
      const noise = document.createElement('canvas')
      noise.width = frequency
      noise.height = floor ? frequency : frequency / 2
      const layer = noise.getContext('2d')!
      for (let y = 0; y < noise.height; y++) {
        for (let x = 0; x < frequency; x++) {
          const value = 120 + random() * 140
          layer.fillStyle = `rgb(${value} ${value} ${value})`
          layer.fillRect(x, y, 1, 1)
        }
      }
      ctx.globalAlpha = 0.083
      ctx.drawImage(noise, 0, 0, size, size)
    }
    ctx.globalAlpha = 1
    ctx.fillStyle = '#15171940'
    for (let i = 0; i < 6200; i++) {
      ctx.fillRect(random() * size, random() * size, random() * 2, random() * 3)
    }
    if (floor) return
    for (const x of [0, 512]) {
      ctx.fillStyle = '#1616151a'
      ctx.fillRect(x, 0, 1, size)
      ctx.fillStyle = '#ffffff36'
      ctx.fillRect(x + 1, 0, 1, size)
      for (const dx of [70, 442]) {
        for (const y of [126, 512, 898]) {
          ctx.beginPath()
          ctx.arc(x + dx, y, 4, 0, 2 * Math.PI)
          ctx.fillStyle = '#28282863'
          ctx.fill()
          ctx.strokeStyle = '#ffffff55'
          ctx.stroke()
        }
      }
    }
  })
  map.wrapS = map.wrapT = T.RepeatWrapping
  return map
}

function ceiling() {
  const grid = texture(1024, 1024, (ctx) => {
    ctx.fillStyle = '#737b7d'
    ctx.fillRect(0, 0, 1024, 1024)
    for (let i = 0; i < 16; i++) {
      const x = (i % 4) * 256
      const y = Math.floor(i / 4) * 256
      ctx.fillStyle = '#dadcda'
      ctx.fillRect(x + 2, y + 2, 252, 252)
      ctx.fillStyle = '#babebc'
      ctx.fillRect(x + 4, y + 4, 250, 250)
    }
    ctx.fillStyle = '#272c3055'
    for (let i = 0; i < 75000; i++) {
      ctx.fillRect(Math.random() * 1024, Math.random() * 1024, 1.8, 1)
    }
    ctx.fillStyle = '#585f63'
    ctx.fillRect(256, 256, 512, 256)
    ctx.fillStyle = '#a4aaac'
    ctx.fillRect(261, 261, 502, 246)
  })
  const panels = texture(1024, 1024, (ctx) => {
    ctx.fillStyle = '#3a3b3c'
    ctx.fillRect(0, 0, 1024, 1024)
    ctx.fillStyle = '#ecf6ff'
    ctx.shadowColor = '#d8f1ff'
    ctx.shadowBlur = 32
    ctx.fillRect(270, 270, 484, 228)
    ctx.shadowBlur = 0
    ctx.fillStyle = '#ffffff'
    for (const y of [310, 380, 450]) ctx.fillRect(278, y, 468, 10)
  })
  for (const map of [grid, panels]) {
    map.wrapS = map.wrapT = T.RepeatWrapping
    map.repeat.set(7, 7)
  }
  return material(0xc6cecf, {
    map: grid,
    emissive: 0xf1faff,
    emissiveMap: panels,
    emissiveIntensity: 1.85,
  })
}

export function exitFace() {
  const sign = texture(256, 96, (ctx) => {
    ctx.fillStyle = '#e5e4d5'
    ctx.fillRect(0, 0, 256, 96)
    ctx.font = 'bold 80px Arial'
    ctx.fillStyle = '#ad3727'
    ctx.fillText('EXIT', 36, 78)
  })
  return new T.MeshBasicMaterial({ map: sign })
}

function exitDoor(room: T.Group) {
  const door = joint(room, 'exit', [0, 0, 7.9])
  const jamb = material(0x515953)
  const steel = material(0x959b99, { metalness: 0.39 })
  const enamel = material(0x798582)
  const glass = material(0x394141, { roughness: 0.24 })
  box(door, jamb, [0, 1.12, -0.034], [1.21, 2.24, 0.068])
  box(door, enamel, [0, 1.08, -0.07], [1.04, 2.14, 0.024])
  box(door, steel, [0, 0.144, -0.085], [0.99, 0.23, 0.009])
  box(door, jamb, [0.26, 1.61, -0.087], [0.24, 0.68, 0.018])
  box(door, glass, [0.26, 1.61, -0.098], [0.19, 0.63, 0.009])
  box(door, steel, [0.41, 0.986, -0.095], [0.08, 0.29, 0.03])
  box(door, steel, [0.35, 1, -0.14], [0.17, 0.028, 0.066], 0.009)
  box(door, steel, [-0.31, 2.071, -0.132], [0.32, 0.09, 0.092])
  const face = exitFace()
  const placard = mesh(door, new T.PlaneGeometry(0.46, 0.17), face, [0, 2.43, -0.1])
  placard.rotation.y = Math.PI
  box(door, jamb, [0, 2.43, -0.048], [0.49, 0.2, 0.1])
  box(door, jamb, [0.25, 0.05, -0.012], [13.5, 0.1, 0.024])
}

function sideDoor(room: T.Group) {
  const jamb = material(0x515953)
  const steel = material(0x959b99, { metalness: 0.39 })
  const enamel = material(0x798582)
  const frame = joint(room, 'side entrance', [7, 0, -0.2])
  for (const side of [-1, 1]) {
    const z = side * 0.828
    box(frame, jamb, [0.082, 1.12, z], [0.242, 2.24, 0.096])
    box(frame, steel, [0.066, 1.1, side * 0.773], [0.04, 2.2, 0.018])
  }
  box(frame, jamb, [0.082, 2.255, 0], [0.242, 0.09, 1.752])
  box(frame, steel, [0.08, 0.004, 0], [0.246, 0.008, 1.56])
  const recess = joint(frame, 'recessed door frame', [0.747, 0, 0])
  recess.rotation.y = 0.605
  for (const side of [-1, 1]) {
    box(recess, jamb, [0, 1.1, side * 0.803], [0.102, 2.2, 0.084])
  }
  box(frame, enamel, [0.694, 2.27, 0], [1.097, 0.078, 1.49])
  box(recess, jamb, [0, 2.233, 0], [0.102, 0.066, 1.69])
  box(frame, enamel, [0.157, 1.1, -0.71], [0.235, 2.2, 0.116])
  box(frame, enamel, [0.638, 1.1, 0.705], [1.15, 2.2, 0.104])
  const door = joint(recess, 'open steel door', [0.06, 0, 0.754])
  door.rotation.y = -T.MathUtils.degToRad(106)
  box(door, enamel, [0, 1.104, -0.759], [0.053, 2.19, 1.52], 0.005)
  for (const y of [0.23, 1.14, 2.03]) {
    box(door, steel, [0, y, 0], [0.065, 0.118, 0.056], 0.01)
  }
  for (const side of [-1, 1]) {
    const x = side * 0.032
    box(door, steel, [x, 0.144, -0.76], [0.01, 0.23, 1.46])
    box(door, jamb, [x, 1.59, -1.117], [0.014, 0.68, 0.248])
    box(door, material(0x394141), [x * 1.3, 1.59, -1.117], [0.01, 0.63, 0.203])
    box(door, steel, [x, 1, -1.39], [0.021, 0.28, 0.082])
    box(door, steel, [side * 0.071, 1, -1.33], [0.068, 0.032, 0.18], 0.01)
  }
  box(frame, jamb, [-0.013, 0.052, -1.88], [0.026, 0.104, 2.04])
  box(frame, jamb, [-0.013, 0.052, 4.48], [0.026, 0.104, 7.24])
  box(frame, jamb, [3.76, 0.052, -0.8], [0.028, 0.104, 4.2])
  const light = new T.PointLight(0xe1f2ff, 3.15, 3.6, 1.7)
  light.position.set(2.58, 2.49, -0.49)
  frame.add(light)
}

export function createRoom(scene: T.Scene) {
  const room = joint(scene, 'office')
  const wall = concrete(false)
  function plane(surface: T.Material, at: Point, w: number, h: number, pitch = 0, yaw = 0) {
    const geometry = new T.PlaneGeometry(w, h, 120, 80)
    const panel = mesh(room, geometry, surface, at)
    panel.rotation.set(pitch, yaw, 0)
    panel.castShadow = false
    panel.updateMatrix()
    const colors = []
    const point = new T.Vector3()
    const positions = geometry.attributes.position
    for (let i = 0; i < positions.count; i++) {
      point.fromBufferAttribute(positions, i).applyMatrix4(panel.matrix)
      const { x, y, z } = point
      const corridor = Math.max(
        T.MathUtils.smoothstep(-z, 2.4, 9.3) * T.MathUtils.smoothstep(-x, 2.6, 5),
        0.75 * T.MathUtils.smoothstep(x, 6.95, 10.6),
      )
      const edgeDistance = pitch
        ? Math.min(Math.abs(x + 6.5), Math.hypot(Math.min(x + 2.6, 0), z - backWall))
        : Math.min(y, height - y)
      const ambient = (1 - 0.6 * Math.exp(-edgeDistance * 5)) * (1 - 0.86 * corridor)
      colors.push(ambient, ambient, ambient)
    }
    geometry.setAttribute('color', new T.Float32BufferAttribute(colors, 3))
    surface.vertexColors = true
  }
  function partition(x: number, z: number, width: number, yaw: number, color: number) {
    const map = wall.clone()
    map.repeat.set(width / height, 1)
    const surface = material(color, { map, bumpMap: map, bumpScale: 0.009 })
    plane(surface, [x, height / 2, z], width, height, 0, yaw)
  }
  partition(2.2, backWall, 9.6, 0, 0xd0d5d1)
  partition(-6.5, -1, 18, Math.PI / 2, 0xf5f8f4)
  partition(-2.6, -6.55, 6.9, -Math.PI / 2, 0x838789)
  partition(-4.55, -10, 3.9, 0, 0x696d71)
  const inward = -Math.PI / 2
  partition(7, -2.08, 2.04, inward, 0xbabebe)
  partition(7, 4.28, 7.24, inward, 0xbabebe)
  const lintel = wall.clone()
  lintel.repeat.set(1.72 / height, 0.66 / height)
  lintel.offset.y = 2.24 / height
  plane(material(0xbabebe, { map: lintel }), [7, 2.57, -0.2], 1.72, 0.66, 0, inward)
  partition(8.89, 1.1, 3.78, Math.PI, 0x848d8e)
  partition(10.78, -1, 4.2, inward, 0xaeb5b7)
  partition(8.89, backWall, 3.78, 0, 0x696d71)
  partition(7, -2.08, 2.04, -inward, 0x838789)
  partition(7, 0.88, 0.44, -inward, 0x838789)
  sideDoor(room)

  partition(0.25, 7.9, 13.5, Math.PI, 0xd0d5d1)
  exitDoor(room)
  const floor = concrete(true)
  floor.repeat.set(7, 7)
  plane(
    material(0xbfc2bd, {
      map: floor,
      roughness: 1,
      roughnessMap: floor,
      bumpMap: floor,
      bumpScale: 0.008,
    }),
    [0, 0, 0],
    21.6,
    21.6,
    -Math.PI / 2,
  )
  const panels = ceiling()
  plane(panels, [0.3, height, -0.15], 21.6, 21.6, Math.PI / 2)

  scene.fog = new T.FogExp2(0xb2bfca, 0.018)
  const sky = new T.HemisphereLight(0xe9f4ff, 0xc6c7c3, 1.47)
  scene.add(sky)
  function overhead(at: Point, target: Point, power: number) {
    const lamp = new T.SpotLight(0xf3fbff, power, 8, 1.22, 0.82, 1.65)
    lamp.position.set(...at)
    lamp.target.position.set(...target)
    lamp.castShadow = true
    lamp.shadow.mapSize.set(1024, 1024)
    lamp.shadow.camera.near = 0.18
    lamp.shadow.normalBias = 0.003
    lamp.shadow.intensity = 0.55
    lamp.shadow.bias = -0.00015
    room.add(lamp, lamp.target)
    return lamp
  }
  const lamp = overhead([-0.8, 2.77, 0.55], [0, 0.9, -0.35], 6.2)
  overhead([1.1, 2.8, -1.95], [0, 1.5, -2.8], 3.8)
  const bounce = new T.PointLight(0xeaf4ff, 4.2, 6, 1.6)
  bounce.position.set(1.7, 1.95, 2.45)
  room.add(bounce)
  const fill = new T.PointLight(0xf6fbff, 10, 7, 1.5)
  fill.position.set(-4.1, 2.15, -0.45)
  room.add(fill)
  const fixture = createFluorescent(room)
  function dim(amount: number) {
    const power = fixture.draw(amount)
    lamp.intensity = 6.2 * (1 - amount) * (0.46 + 0.54 * power)
    sky.intensity = 0.85 + 0.62 * power
    fill.intensity = 8.6 * power
    panels.emissiveIntensity = 1.85 * (1 - amount)
  }
  return { dim, fixture }
}
