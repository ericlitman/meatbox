import './styles.css'
import { createScene } from './scene/createScene'
import { createSoundscape } from './scene/soundscape'

const audio = createSoundscape()
const sound = document.querySelector('button')!
sound.addEventListener('click', () => {
  const enabled = audio.toggle()
  sound.setAttribute('aria-pressed', String(enabled))
  sound.setAttribute('aria-label', enabled ? 'Mute sound' : 'Unmute sound')
})

await document.fonts.load('800 164px Archivo')
createScene(document.querySelector('canvas')!, audio)
