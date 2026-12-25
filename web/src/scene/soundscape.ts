import type { Behavior } from './behaviors'
import type { Cue } from './cues'
import { createFoley } from './foley'

const clips = [
  'groan_1',
  'groan_2',
  'groan_clock',
  'cooler_seethe',
  'airplane_fly',
  'chair_whee',
  'poster_fair',
  'stamp_buddy',
  'stamp_reads',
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

export function createSoundscape({ speech = true, autoplay = false } = {}) {
  const context = new AudioContext()
  const master = new GainNode(context, { gain: 0 })
  master.connect(context.destination)
  function createMix() {
    const output = new GainNode(context)
    output.connect(master)
    const room = concreteRoom(context, output)
    const foleyBus = new GainNode(context, { gain: 0.72 })
    foleyBus.connect(room)
    return { output, room, foley: createFoley(context, foleyBus) }
  }
  let mix = createMix()
  const buffers = new Map<Clip, AudioBuffer>()
  const analyser = new AnalyserNode(context, { fftSize: 256, smoothingTimeConstant: 0.45 })
  const samples = new Float32Array(analyser.fftSize)
  let level = 0
  let sampledAt = 0
  const cooler = cycle('cooler_come_on', 'cooler_just_stood', 'cooler_seconds', 'cooler_seethe')
  const sigh = cycle('pure_sigh', 'groan_1', 'sigh_another', 'groan_2', 'sigh_sure')
  const clock = cycle('clock_319', 'groan_clock')
  const confession = cycle('stamp_buddy', 'stamp_reads')
  const poster = cycle('poster_fair', 'poster_morale')
  const trash = cycle('trash_nobody', 'trash_lost', 'trash_fine')
  const collapse = cycle('collapse_stop', 'collapse_why')
  const composure = cycle('composure_fine', 'composure_back')
  let muted = true
  let unlocked = false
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
  if (speech) for (const clip of clips) load(clip).catch(console.error)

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
    signal.connect(volume).connect(clip === 'stare_proxy' ? master : mix.room)
    volume.connect(analyser)
    voice = { source, volume }
    source.onended = () => {
      volume.disconnect()
      if (voice?.source === source) voice = undefined
    }
    source.start(start)
    lastVoice = clip
    quietUntil = start + (quiet ? 5.5 : 7 + Math.random() * 5)
    return true
  }

  function getSpeechLevel() {
    if (!voice || muted || document.hidden || context.state !== 'running') {
      level = 0
      return level
    }
    analyser.getFloatTimeDomainData(samples)
    let energy = 0
    for (const sample of samples) energy += sample * sample
    const rms = Math.sqrt(energy / samples.length)
    const target = Math.min(1, Math.sqrt(Math.max(0, rms - 0.003) * 10))
    const elapsed = context.currentTime - sampledAt
    sampledAt = context.currentTime
    level += (target - level) * (1 - Math.exp(-elapsed / (target > level ? 0.021 : 0.059)))
    return level < 0.015 ? 0 : level
  }

  function play(cue: Cue, active: Behavior | null) {
    if (muted || document.hidden || context.state !== 'running') return
    lastCue = cue
    const canMurmur = !voice && context.currentTime >= quietUntil
    if (cue === 'sigh' && canMurmur && Math.random() < 0.8) {
      if (say(sigh(), true)) return
    }
    mix.foley(cue, active)
    switch (cue) {
      case 'airplaneVerdict':
        say('airplane_fly')
        break
      case 'stampWhisper':
        say(confession())
        break
      case 'chairWhee':
        say('chair_whee')
        break
      case 'posterReply':
        say(poster())
        break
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
      case 'clockWatch':
        if (canMurmur && Math.random() < (cue === 'clockWatch' ? 0.72 : 0.3)) {
          say(clock(), true, 0.4)
        }
        break
    }
  }

  const gestures = ['pointerdown', 'keydown', 'touchstart', 'click']
  function stopListening() {
    for (const event of gestures) window.removeEventListener(event, unlock, true)
  }

  function unlock() {
    if (muted || document.hidden) return
    if (!unlocked && navigator.userActivation && !navigator.userActivation.isActive) return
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
    unlocked = true
    fade(master.gain, 1, 0.25)
  }

  function sync() {
    window.clearTimeout(suspendTimer)
    if (muted || document.hidden) {
      stopListening()
      if (muted) stopVoice()
      fade(master.gain, 0, 0.06)
      if (context.state !== 'suspended') {
        suspendTimer = window.setTimeout(() => {
          if (muted) {
            mix.output.disconnect()
            mix = createMix()
          }
          void context.suspend()
        }, 80)
      }
    } else if (context.state === 'running') {
      start()
    } else {
      if (unlocked || navigator.userActivation?.isActive) unlock()
      else listen()
      if (autoplay) context.resume().catch(() => {})
    }
  }

  context.addEventListener('statechange', sync)
  document.addEventListener('visibilitychange', sync)
  sync()

  return {
    play,
    getSpeechLevel,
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
