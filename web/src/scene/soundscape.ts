import type { Behavior } from './behaviors'
import type { Cue } from './cues'
import { createFoley, whiteNoise } from './foley'

const clips = [
  'pure_sigh',
  'sigh_another',
  'sigh_sure',
  'stare_proxy',
  'cooler_come_on',
  'cooler_just_stood',
  'cooler_seconds',
  'collapse_stop',
  'collapse_why',
  'scream_hands',
  'composure_fine',
  'composure_back',
  'spiral_approved',
  'forehead_stamp',
  'poster_morale',
  'clock_319',
  'trash_nobody',
  'trash_lost',
  'trash_fine',
] as const
type Clip = (typeof clips)[number]

function cycle(...choices: Clip[]) {
  let index = 0
  return () => choices[index++ % choices.length]
}

function concreteRoom(context: AudioContext, master: GainNode) {
  const impulse = context.createBuffer(2, context.sampleRate * 0.45, context.sampleRate)
  for (let side = 0; side < 2; side++) {
    const samples = impulse.getChannelData(side)
    for (let i = 0; i < samples.length; i++) {
      const time = i / context.sampleRate
      if (time > 0.021) samples[i] = (Math.random() - 0.5) * 0.057 * Math.exp(-time * 13)
    }
    samples[Math.round(context.sampleRate * (0.028 + side * 0.006))] = 0.62
    samples[Math.round(context.sampleRate * (0.071 - side * 0.008))] = -0.37
  }
  const room = context.createGain()
  const reflections = new ConvolverNode(context, { buffer: impulse, disableNormalization: true })
  const wet = new GainNode(context, { gain: 0.18 })
  room.connect(master)
  room.connect(reflections).connect(wet).connect(master)
  return room
}

function startAmbience(context: AudioContext, room: AudioNode) {
  for (const frequency of [60, 120]) {
    const hum = new OscillatorNode(context, { frequency })
    hum.connect(new GainNode(context, { gain: frequency === 60 ? 0.009 : 0.005 })).connect(room)
    hum.start()
  }
  const air = new AudioBufferSourceNode(context, { buffer: whiteNoise(context, 5), loop: true })
  const vent = new BiquadFilterNode(context, { type: 'lowpass', frequency: 590 })
  air
    .connect(vent)
    .connect(new GainNode(context, { gain: 0.11 }))
    .connect(room)
  air.start()
}

function muffle(context: AudioContext, source: AudioNode) {
  const palms = new BiquadFilterNode(context, { type: 'lowpass', frequency: 510, Q: 0.5 })
  const warmth = new BiquadFilterNode(context, {
    type: 'peaking',
    frequency: 240,
    Q: 1.1,
    gain: 4,
  })
  const curve = Float32Array.from({ length: 1025 }, (_, i) => Math.tanh((i / 512 - 1) * 2))
  const saturation = new WaveShaperNode(context, { curve, oversample: '2x' })
  return source.connect(palms).connect(warmth).connect(saturation)
}

export function createSoundscape() {
  const context = new AudioContext()
  const master = new GainNode(context, { gain: 0 })
  master.connect(context.destination)
  const room = concreteRoom(context, master)
  const foleyBus = new GainNode(context, { gain: 0.72 })
  foleyBus.connect(room)
  const foley = createFoley(context, foleyBus)
  const buffers = new Map<Clip, AudioBuffer>()
  const cooler = cycle('cooler_come_on', 'cooler_just_stood', 'cooler_seconds')
  const trash = cycle('trash_nobody', 'trash_lost', 'trash_fine')
  const collapse = cycle('collapse_stop', 'collapse_why')
  const composure = cycle('composure_fine', 'composure_back')
  let muted = false
  let ambienceStarted = false
  let suspendTimer: number | undefined
  let lastCue: Cue | null = null
  let lastVoice: Clip | null = null
  let quietUntil = 0
  let voice: { source: AudioBufferSourceNode; volume: GainNode } | undefined

  async function load(clip: Clip) {
    const response = await fetch(`/audio/${clip}.mp3`)
    if (!response.ok) throw new Error(`${clip}: HTTP ${response.status}`)
    buffers.set(clip, await context.decodeAudioData(await response.arrayBuffer()))
  }
  for (const clip of clips) load(clip).catch(console.error)

  function fade(gain: AudioParam, target: number, seconds: number) {
    const now = context.currentTime
    const from = gain.value
    gain.cancelScheduledValues(now)
    gain.setValueAtTime(from, now)
    gain.linearRampToValueAtTime(target, now + seconds)
  }

  function stopVoice() {
    if (!voice) return context.currentTime
    fade(voice.volume.gain, 0, 0.035)
    const end = context.currentTime + 0.035
    voice.source.stop(end)
    voice = undefined
    return end
  }

  function say(clip: Clip, quiet = false, delay = 0) {
    const buffer = buffers.get(clip)
    const now = context.currentTime
    if (!buffer || (quiet && (voice || now < quietUntil))) return false
    const start = stopVoice() + delay
    const source = new AudioBufferSourceNode(context, { buffer })
    const signal = clip === 'scream_hands' ? muffle(context, source) : source
    const gain = quiet ? 0.52 : clip === 'scream_hands' ? 0.44 : 0.82
    const volume = new GainNode(context, { gain })
    signal.connect(volume).connect(clip === 'stare_proxy' ? master : room)
    voice = { source, volume }
    source.onended = () => {
      if (voice?.source === source) voice = undefined
    }
    source.start(start)
    lastVoice = clip
    quietUntil = start + 7 + Math.random() * 5
    return true
  }

  function play(cue: Cue, active: Behavior | null) {
    if (muted || document.hidden || context.state !== 'running') return
    lastCue = cue
    if (cue === 'sigh') {
      const roll = Math.random()
      if (roll < 0.32 && say(Math.random() < 0.5 ? 'sigh_another' : 'sigh_sure', true)) return
      if (roll < 0.75 && say('pure_sigh', true)) return
    }
    foley(cue)
    switch (cue) {
      case 'trashDeepSigh':
        say('pure_sigh')
        break
      case 'cameraStareWhisper':
        say('stare_proxy')
        break
      case 'trashWhisper':
        say(trash())
        break
      case 'coolerAngry':
        say(cooler())
        break
      case 'collapseVocal':
        say(collapse())
        break
      case 'screamIntoHands':
        say('scream_hands')
        break
      case 'regainComposure':
        say(composure())
        break
      case 'spiralVocal':
        say(active === 'foreheadStamp' ? 'forehead_stamp' : 'spiral_approved')
        break
      case 'posterGlance':
        if (Math.random() < 0.45) say('poster_morale', true)
        break
      case 'clockSnapBack':
        if (Math.random() < 0.3) say('clock_319', true, 0.4)
        break
    }
  }

  const gestures = ['pointerdown', 'keydown', 'touchstart', 'click']
  function stopListening() {
    for (const event of gestures) window.removeEventListener(event, unlock, true)
  }

  function unlock() {
    if (muted || document.hidden) return
    if (!ambienceStarted && navigator.userActivation && !navigator.userActivation.isActive) return
    stopListening()
    void context.resume().catch(listen)
  }

  function listen() {
    if (muted || document.hidden) return
    for (const event of gestures) window.addEventListener(event, unlock, true)
  }

  function start() {
    if (context.state !== 'running' || muted || document.hidden) return
    stopListening()
    if (!ambienceStarted) {
      startAmbience(context, room)
      ambienceStarted = true
    }
    fade(master.gain, 1, 0.25)
  }

  function sync() {
    window.clearTimeout(suspendTimer)
    if (muted || document.hidden) {
      stopListening()
      if (muted) stopVoice()
      fade(master.gain, 0, 0.06)
      suspendTimer = window.setTimeout(() => void context.suspend(), 80)
    } else if (context.state === 'running') {
      start()
    } else {
      if (ambienceStarted || navigator.userActivation?.isActive) unlock()
      else listen()
    }
  }

  context.addEventListener('statechange', start)
  document.addEventListener('visibilitychange', sync)
  sync()

  return {
    play,
    toggle() {
      muted = !muted
      sync()
      return !muted
    },
    getState: () => ({
      muted,
      contextState: context.state,
      loadedClipCount: buffers.size,
      totalClipCount: clips.length,
      lastCue,
      lastVoice,
    }),
  }
}
