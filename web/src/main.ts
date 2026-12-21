import './styles.css'
import { createScene } from './scene/createScene'
import { createSoundscape } from './scene/soundscape'

const audio = createSoundscape()
const sound = document.querySelector('button')!
const motion = matchMedia('(prefers-reduced-motion: reduce)')
function show(enabled: boolean) {
  sound.setAttribute('aria-pressed', String(enabled))
  sound.setAttribute('aria-label', enabled ? 'Mute sound' : 'Unmute sound')
}
function still() {
  sound.hidden = motion.matches
  if (motion.matches && !audio.getState().muted) show(audio.toggle())
}
sound.addEventListener('click', () => show(audio.toggle()))
motion.addEventListener('change', still)
still()

await document.fonts.load('800 164px Archivo').catch(console.error)
createScene(document.querySelector('canvas')!, audio)
