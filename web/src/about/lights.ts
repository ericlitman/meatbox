import * as T from 'three'
import type { Office } from '../scene/createScene'

const { lerp, smoothstep } = T.MathUtils
const black = 1e-4

function lampLevel(age: number) {
  if (age < 0) return 1
  if (age < 0.045) return 0.28
  if (age < 0.09) return 0.72
  return 0.72 * Math.exp((0.09 - age) / 0.026)
}

export function createLights({ scene, renderer, worker }: Office) {
  const { left, right } = worker
  const fog = scene.fog as T.FogExp2
  const haze = fog.density
  const whites = [left, right].map(({ white }) => white.material as T.MeshStandardMaterial)
  const glints = [left, right].map(({ glint }) => {
    const own = (glint.material as T.MeshStandardMaterial).clone()
    glint.material = own
    return own
  })
  for (const eye of [...whites, ...glints]) {
    eye.emissive.copy(eye.color)
    eye.emissiveIntensity = 0
  }
  let start: number | undefined
  const ageAt = (time: number) => (start === undefined ? -1 : time - start)
  function lidsAt(age: number) {
    const blink = smoothstep(age, 0.42, 0.48) - smoothstep(age, 0.51, 0.59)
    return blink + smoothstep(age, 0.8, 0.86)
  }
  return {
    cut(time: number) {
      start ??= time
    },
    draw(time: number) {
      const age = ageAt(time)
      const level = lampLevel(age)
      if (level === 1) return
      const shut = lidsAt(age)
      for (const { eye, lid, pupil } of [left, right]) {
        eye.scale.setScalar(1.3)
        lid.scale.setScalar(1.45)
        lid.rotation.x = lerp(-0.7, 1.47, shut)
        pupil.position.y = 0.007
      }
      const glow = shut < 0.8 ? 1 - level : 0
      const exposure = Math.max(level, black)
      renderer.toneMappingExposure = exposure
      fog.density = haze * level
      for (const eye of whites) eye.emissiveIntensity = (0.62 * glow) / exposure
      for (const eye of glints) eye.emissiveIntensity = (1.6 * glow) / exposure
    },
  }
}
