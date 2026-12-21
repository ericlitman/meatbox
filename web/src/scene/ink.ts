import * as T from 'three'
import { desktop, ink } from './desk'
import { texture, type Point } from './model'

const verdicts = ['APPROVED', 'DENIED', 'FINE', 'WHATEVER', 'SURE', 'NOTED']

export function createVerdicts() {
  let remaining: string[] = []
  let previous: string
  return () => {
    if (!remaining.length) remaining = verdicts.slice()
    const choices = remaining.filter((word) => word !== previous)
    previous = choices[T.MathUtils.randInt(0, choices.length - 1)]
    remaining.splice(remaining.indexOf(previous), 1)
    return previous
  }
}

export const randomVerdict = createVerdicts()

export function impression(word: string) {
  return texture(512, 192, (ctx) => {
    ctx.strokeStyle = ctx.fillStyle = ink
    ctx.lineWidth = 19
    ctx.strokeRect(12, 12, 488, 168)
    ctx.font = '900 157px Archivo'
    ctx.textAlign = 'center'
    ctx.fillText(word, 256, 151, 446)
    for (let i = 0; i < 850; i++) {
      ctx.clearRect(Math.random() * 512, Math.random() * 192, 3, 3)
    }
  })
}

function foreheadDecal() {
  const patch = new T.PlaneGeometry(0.192, 0.076, 40, 12)
  const vertices = patch.attributes.position
  for (let i = 0; i < vertices.count; i++) {
    const x = vertices.getX(i)
    const y = vertices.getY(i) + 0.096
    const high = y > 0.089
    const t = (y - 0.089) / (high ? 0.061 : 0.065)
    const width = 0.14 + t * (high ? -0.018 : 0.006)
    const depth = 0.138 + t * (high ? -0.023 : 0.002)
    const center = -0.011 - t * (high ? 0.004 : 0.007)
    vertices.setXYZ(i, x, y, center + depth * Math.sqrt(1 - (x / width) ** 2) + 0.001)
  }
  return patch
}

function layer(parent: T.Group, shape: T.PlaneGeometry, resolution: number) {
  const map = texture(resolution, resolution / 2, () => {})
  const surface = new T.MeshBasicMaterial({ map, transparent: true, depthWrite: false })
  const print = new T.Mesh(shape, surface)
  parent.add(print)
  print.visible = false
  const ctx = map.image.getContext('2d')!
  const { width, height } = shape.parameters
  let count = 0
  function stamp(die: HTMLCanvasElement, x: number, y: number, angle: number, size: number) {
    ctx.save()
    ctx.translate(map.image.width / 2, map.image.height / 2)
    ctx.scale(map.image.width / width, map.image.height / height)
    ctx.translate(x, y)
    ctx.rotate(angle)
    ctx.globalCompositeOperation = 'multiply'
    ctx.globalAlpha = 0.69
    ctx.drawImage(die, -size / 2, -size * 0.19, size, size * 0.38)
    ctx.restore()
    count++
    map.needsUpdate = true
    print.visible = true
  }
  return { print, stamp, count: () => count }
}

export function createInkMarks(head: T.Group, desk: T.Group) {
  const dies = new Map(verdicts.map((word) => [word, impression(word).image]))
  const next = () => dies.get(randomVerdict())!
  const brow = layer(head, foreheadDecal(), 512)
  const top = layer(desk, new T.PlaneGeometry(1.9, 0.87), 2048)
  top.print.position.y = desktop + 0.0007
  top.print.rotation.x = -Math.PI / 2
  const jitter = T.MathUtils.randFloatSpread
  return {
    forehead() {
      brow.stamp(next(), jitter(0.076), jitter(0.026), jitter(0.27), 0.103)
    },
    opacity: () => Number(brow.print.visible),
    counts: () => ({ desk: top.count(), forehead: brow.count() }),
    desk([x, , z]: Point, yaw: number) {
      top.stamp(next(), x, z, -(yaw + Math.PI), 0.116)
    },
  }
}
