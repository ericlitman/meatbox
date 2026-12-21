import * as T from 'three'
import { contact, cylinder, joint, material, mesh, texture } from './model'

export const stowedX = -1.035
export const pulledX = -1.855
export const basketZ = -0.615
export const rimHeight = 0.386
const fullThreshold = 16
const rimRadius = 0.18
const baseRadius = 0.135

function wireMesh() {
  const lattice = texture(128, 128, (ctx) => {
    ctx.strokeStyle = '#fff'
    ctx.lineWidth = 13
    ctx.beginPath()
    for (let i = -1; i <= 1; i++) {
      ctx.moveTo(i * 128, 0)
      ctx.lineTo(i * 128 + 128, 128)
      ctx.moveTo(i * 128, 128)
      ctx.lineTo(i * 128 + 128, 0)
    }
    ctx.stroke()
  })
  lattice.wrapS = lattice.wrapT = T.RepeatWrapping
  lattice.repeat.set(29, 12)
  return material(0x272b2c, {
    map: lattice,
    metalness: 0.47,
    transparent: true,
    depthWrite: false,
    side: T.DoubleSide,
  })
}

export function foldedSheet() {
  const paper = new T.PlaneGeometry(0.19, 0.166, 6, 5)
  paper.rotateX(-Math.PI / 2)
  const points = paper.attributes.position
  for (let i = 0; i < points.count; i++) {
    const x = points.getX(i)
    const y = (i % 2) * 0.031 + Math.abs(x) * 0.47 + T.MathUtils.randFloatSpread(0.05)
    points.setXYZ(i, x * 0.85, y, points.getZ(i) + T.MathUtils.randFloatSpread(0.028))
  }
  paper.computeVertexNormals()
  return paper
}

export function createBasket(scene: T.Scene) {
  const basket = joint(scene, 'wastebasket', [stowedX, 0, basketZ])
  basket.visible = false
  const steel = material(0x383e43, { metalness: 0.48, roughness: 0.37 })
  const shadow = contact(basket, [0, 0.003, 0], 0.65, 0.54, 0.75)
  cylinder(basket, steel, [0, 0.014, 0], baseRadius, 0.028)
  const rim = new T.TorusGeometry(rimRadius, 0.009, 10, 56)
  mesh(basket, rim, steel, [0, rimHeight, 0]).rotation.x = Math.PI / 2
  const cage = new T.CylinderGeometry(rimRadius, baseRadius, rimHeight, 56, 1, true)
  const body = mesh(basket, cage, wireMesh(), [0, rimHeight / 2, 0])
  body.castShadow = false
  for (let i = 0; i < 10; i++) {
    const rib = joint(basket, 'rib')
    rib.rotation.y = (i * Math.PI) / 5
    const radius = (rimRadius + baseRadius) / 2
    const wire = cylinder(rib, steel, [0, rimHeight / 2, radius], 0.0038, rimHeight)
    wire.rotation.x = Math.atan2(rimRadius - baseRadius, rimHeight)
  }

  const paper = material(0xfffdf4, { side: T.DoubleSide, flatShading: true })
  const scraps = Array.from({ length: fullThreshold }, () =>
    mesh(basket, foldedSheet(), paper, [0, 0, 0]),
  )
  let count = 0
  function fill(amount: number) {
    count += amount
    const height = 0.52 * (1 - Math.exp(-count / 8.4))
    for (const [index, scrap] of scraps.entries()) {
      scrap.visible = index < count
      if (!scrap.visible) continue
      const t = index / Math.min(count, scraps.length)
      const angle = 2.4 * index
      const radius = 0.02 + 0.043 * t
      scrap.position.set(radius * Math.cos(angle), 0.03 + t * height, radius * Math.sin(angle))
      scrap.rotation.set(0.52 * Math.sin(angle), angle, 0.57 * Math.cos(angle))
    }
    scraps[Math.min(count, scraps.length) - 1].rotation.y += count
  }
  fill(10)

  return {
    basket,
    shadow,
    scraps,
    fill,
    isFull: () => count >= fullThreshold,
    topUp() {
      if (count < fullThreshold) fill(fullThreshold - count)
    },
    empty() {
      count = 0
      for (const scrap of scraps) scrap.visible = false
    },
    slide(t: number, end = pulledX) {
      basket.visible = t > 0
      basket.position.x = T.MathUtils.lerp(stowedX, end, t)
    },
    state: () => ({
      position: basket.visible ? 'pulledOut' : 'stowed',
      trashPaperCount: count,
    }),
  }
}
