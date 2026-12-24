import './styles.css'
import { emitCue } from '../scene/cues'
import { createScene } from '../scene/createScene'
import { createSoundscape } from '../scene/soundscape'
import { createAboutPanel, type About } from './panel'
import { nameLine, versionLine } from './paperwork'
import { font as engraved } from './plate'

declare global {
  interface Window {
    meatboxAbout?: About
    meatboxRoom?: {
      moved(x: number, y: number, time: number): void
      lightsOut(): void
    }
  }
}

const about = window.meatboxAbout ?? {
  name: 'Meatbox',
  version: '0.1.9',
  build: '1',
  copyright: 'Copyright 2026 Eric Litman',
}
const find = <E extends HTMLElement>(selector: string) => document.querySelector<E>(selector)!
const [form, name, version] = [find('.form'), find('h1'), find('.form p')]
const [plate, exit, sound] = [find('.plate'), find('a'), find('button')]
name.textContent = about.name
version.textContent = `Version ${about.version}`
place(name, nameLine.left, nameLine.top, `850 ${nameLine.size}px Archivo`)
place(version, versionLine.left, versionLine.top, `700 ${versionLine.size}px Archivo`)

function place(element: HTMLElement, left: number, top: number, font: string) {
  element.style.font = font
  element.style.lineHeight = '1'
  element.style.left = `${left}px`
  element.style.top = `${top}px`
}

const motion = matchMedia('(prefers-reduced-motion: reduce)')
const audio = createSoundscape({ speech: false, autoplay: true })
await document.fonts.load(engraved).catch(console.error)

let panel!: ReturnType<typeof createAboutPanel>
const office: ReturnType<typeof createScene> = createScene(
  find('canvas'),
  audio,
  (room) => {
    panel = createAboutPanel(
      room,
      about,
      { form, plate, exit },
      motion,
      (ax, az) => office.shove(ax, az),
      () => document.body.classList.add('lit'),
    )
    return panel
  },
)

const { before, middle, after, left, year, right } = panel.plateLayout
for (const [text, x] of [
  [before, left],
  [middle, year],
  [after, right],
] as const) {
  const span = document.createElement('span')
  span.textContent = text
  place(span, x, 53, engraved)
  plate.append(span)
}

const muteKey = 'meatbox-about-muted'
function remembered() {
  try {
    return localStorage.getItem(muteKey) === 'true'
  } catch {
    return false
  }
}
let muted = remembered()
function listen() {
  sound.hidden = motion.matches
  const audible = !muted && !motion.matches
  if (audible === audio.getState().muted) audio.toggle()
  sound.setAttribute('aria-pressed', String(audible))
  sound.setAttribute('aria-label', audible ? 'Mute sound' : 'Unmute sound')
}
sound.addEventListener('click', () => {
  muted = !muted
  try {
    localStorage.setItem(muteKey, String(muted))
  } catch {}
  listen()
})
motion.addEventListener('change', listen)
listen()

function lightExit() {
  const lit = exit.matches(':hover, :focus-visible')
  panel.lightExit(lit)
  if (lit && !motion.matches) emitCue('bulbFlicker')
  if (motion.matches) office.render()
}
for (const event of ['pointerenter', 'pointerleave', 'focus', 'blur']) {
  exit.addEventListener(event, lightExit)
}

window.meatboxRoom = {
  moved: panel.moved,
  lightsOut() {
    if (motion.matches) return
    document.body.classList.add('dark')
    panel.lightsOut()
  },
}
if (!window.meatboxAbout) {
  const follow = (time: number) => {
    panel.moved(window.screenX, window.screenY, time)
    requestAnimationFrame(follow)
  }
  requestAnimationFrame(follow)
}
