import * as T from 'three'
import { emitCue } from '../scene/cues'
import type { Office, Panel } from '../scene/createScene'
import type { Visit } from '../scene/visitors'
import { createDrag } from './drag'
import { createExitSign, face } from './exitSign'
import { createGaze } from './gaze'
import { createLights } from './lights'
import { createPaperwork, page } from './paperwork'
import { pin } from './pin'
import { createPlate, engraving } from './plate'

export type About = { name: string; version: string; build: string; copyright: string }
const upright = 1.4
const uprightSpread = { across: 0.3, down: 0.32 }

type Layers = { form: HTMLElement; plate: HTMLElement; exit: HTMLElement }

function rollVisitor(): Visit | undefined {
  const roll = Math.random()
  if (roll < 1 / 20) return 'suitMan'
  if (roll < 1 / 20 + 1 / 50) return 'janitor'
}

export function createAboutPanel(
  office: Office,
  about: About,
  layers: Layers,
  motion: MediaQueryList,
  shoveRoom: (ax: number, az: number) => void,
  onLit: () => void,
) {
  const { scene, desk, worker } = office
  const plate = createPlate(desk, about.copyright)
  const paperwork = createPaperwork(desk, about.name, `Version ${about.version}`, about.build)
  const sign = createExitSign(scene)
  const gaze = createGaze(worker)
  const lights = createLights(office)
  const acceleration = new T.Vector2()
  function shove(ax: number, az: number) {
    acceleration.set(ax, az)
    shoveRoom(ax, az)
  }
  const drag = createDrag(shove)
  const pins = [
    pin(layers.form, paperwork.front, page),
    pin(layers.plate, plate.surface, engraving),
    pin(layers.exit, sign.placard, face),
  ]
  let view: T.PerspectiveCamera
  let opened = false
  let clock = 0
  let visitor = rollVisitor()
  let visitIn = T.MathUtils.randFloat(2, 6)

  const panel: Panel = {
    frame(camera) {
      view = camera
      camera.clearViewOffset()
      camera.position.set(0.5, 1.5, 3.75)
      if (camera.aspect < upright) {
        const spread = Math.max(uprightSpread.across / camera.aspect, uprightSpread.down)
        camera.fov = T.MathUtils.radToDeg(2 * Math.atan(spread))
        camera.lookAt(-0.05, 1.2, -0.4)
        sign.hang(-0.62, -0.7)
      } else {
        camera.fov = 30.5
        camera.lookAt(-0.2, 1.15, -0.4)
        sign.hang(-2.38, -2.2)
      }
    },
    update(dt) {
      drag.update(dt)
      const { x, y } = acceleration
      sign.update(dt, x, y)
      paperwork.update(dt, y)
      if (!office.staring()) return
      plate.update(dt)
      gaze.update(dt)
      visitIn -= dt
      if (visitor && visitIn <= 0) {
        office.triggerVisitor(visitor)
        visitor = undefined
      }
    },
    lightsOn() {
      opened = true
      onLit()
    },
    draw(time) {
      const reduced = motion.matches
      if (opened) {
        opened = false
        lights.strike(time)
        if (!reduced) emitCue('bulbRestore')
      }
      clock = time
      sign.draw(reduced)
      paperwork.draw()
      plate.draw(reduced)
      if (office.staring() && !reduced) gaze.draw(time, plate.glance())
      lights.draw(time, reduced)
      view.updateMatrixWorld()
      for (const place of pins) place(view)
    },
  }
  return {
    ...panel,
    plateLayout: plate.layout,
    lightExit: sign.light,
    moved: drag.moved,
    shove,
    lightsOut() {
      lights.cut(clock)
      emitCue('lightsOut')
    },
  }
}
