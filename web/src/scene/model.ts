import * as T from 'three'
import { RoundedBoxGeometry } from 'three/addons/geometries/RoundedBoxGeometry.js'

export type Point = [number, number, number]

export function material(
  color: T.ColorRepresentation,
  options: T.MeshStandardMaterialParameters = {},
) {
  return new T.MeshStandardMaterial({ color, roughness: 0.76, ...options })
}

export function joint(parent: T.Object3D, name: string, at: Point = [0, 0, 0]) {
  const node = new T.Group()
  node.name = name
  node.position.set(...at)
  parent.add(node)
  return node
}

export function mesh<G extends T.BufferGeometry>(
  parent: T.Object3D,
  geometry: G,
  surface: T.Material,
  at: Point,
) {
  const part = new T.Mesh(geometry, surface)
  part.position.set(...at)
  part.castShadow = part.receiveShadow = true
  parent.add(part)
  return part
}

export function box(parent: T.Object3D, surface: T.Material, at: Point, size: Point, radius = 0) {
  const geometry = radius ? new RoundedBoxGeometry(...size, 3, radius) : new T.BoxGeometry(...size)
  return mesh(parent, geometry, surface, at)
}

export function oval(parent: T.Object3D, surface: T.Material, at: Point, radii: Point) {
  const part = mesh(parent, new T.SphereGeometry(1, 32, 20), surface, at)
  part.scale.set(...radii)
  return part
}

export function cylinder(
  parent: T.Object3D,
  surface: T.Material,
  at: Point,
  radius: number,
  height: number,
  bottom = radius,
) {
  return mesh(parent, new T.CylinderGeometry(radius, bottom, height, 48), surface, at)
}

export function curve(parent: T.Object3D, surface: T.Material, points: Point[], radius: number) {
  const path = new T.CatmullRomCurve3(points.map((p) => new T.Vector3(...p)))
  return mesh(parent, new T.TubeGeometry(path, 16, radius, 8), surface, [0, 0, 0])
}

type Ring = [y: number, width: number, depth: number, z?: number, x?: number]

export function sculpt(parent: T.Object3D, surface: T.Material, rings: Ring[]) {
  const segments = 40
  const vertices = []
  const faces = []
  for (const [row, [y, width, depth, z = 0, x = 0]] of rings.entries()) {
    for (let i = 0; i < segments; i++) {
      const a = (2 * Math.PI * i) / segments
      vertices.push(x + width * Math.sin(a), y, z + depth * Math.cos(a))
      if (row === 0) continue
      const b = row * segments + i
      const c = row * segments + ((i + 1) % segments)
      faces.push(b - segments, c - segments, b, b, c - segments, c)
    }
  }
  const geometry = new T.BufferGeometry()
  geometry.setAttribute('position', new T.Float32BufferAttribute(vertices, 3))
  geometry.setIndex(faces)
  geometry.computeVertexNormals()
  return mesh(parent, geometry, surface, [0, 0, 0])
}

export function texture(
  width: number,
  height: number,
  draw: (ctx: CanvasRenderingContext2D) => void,
) {
  const canvas = document.createElement('canvas')
  canvas.width = width
  canvas.height = height
  draw(canvas.getContext('2d')!)
  const map = new T.CanvasTexture(canvas)
  map.colorSpace = T.SRGBColorSpace
  map.anisotropy = 8
  return map
}

const falloff = texture(128, 128, (ctx) => {
  const fill = ctx.createRadialGradient(64, 64, 0, 64, 64, 64)
  fill.addColorStop(0, '#fff')
  fill.addColorStop(0.5, '#ffffff80')
  fill.addColorStop(1, '#ffffff00')
  ctx.fillStyle = fill
  ctx.fillRect(0, 0, 128, 128)
})

export function contact(
  parent: T.Object3D,
  at: Point,
  width: number,
  depth: number,
  opacity: number,
) {
  const shadow = new T.Mesh(
    new T.PlaneGeometry(width, depth),
    new T.MeshBasicMaterial({
      color: 0x080b10,
      map: falloff,
      transparent: true,
      depthWrite: false,
      opacity,
    }),
  )
  shadow.position.set(...at)
  shadow.rotation.x = -Math.PI / 2
  parent.add(shadow)
  return shadow
}
