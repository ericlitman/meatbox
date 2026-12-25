import type { Behavior } from './behaviors'
import type { Cue } from './cues'

function whiteNoise(context: AudioContext, seconds: number) {
  const buffer = context.createBuffer(1, context.sampleRate * seconds, context.sampleRate)
  const samples = buffer.getChannelData(0)
  for (let i = 0; i < samples.length; i++) samples[i] = Math.random() * 2 - 1
  return buffer
}

export function createFoley(context: AudioContext, room: AudioNode) {
  const noise = whiteNoise(context, 3)
  const clock = new StereoPannerNode(context, { pan: 0.34 })
  clock.connect(room)
  let stomping = false
  let stream: GainNode | undefined

  return function play(cue: Cue, active: Behavior | null) {
    const now = context.currentTime
    const pitch = 0.96 + Math.random() * 0.08
    let output = room

    function envelope(start: number, length: number, level: number, attack: number) {
      const volume = context.createGain()
      volume.gain.setValueAtTime(0, start)
      volume.gain.linearRampToValueAtTime(level, start + attack)
      volume.gain.exponentialRampToValueAtTime(0.00001, start + length)
      volume.connect(output)
      return volume
    }

    function rustle(
      offset: number,
      length: number,
      hz: number,
      level: number,
      attack = 0.002,
      endHz = hz,
      q = 0.85,
    ) {
      const start = now + offset
      const source = new AudioBufferSourceNode(context, { buffer: noise })
      const filter = new BiquadFilterNode(context, { type: 'bandpass', Q: q })
      filter.frequency.setValueAtTime(hz * pitch, start)
      filter.frequency.exponentialRampToValueAtTime(endHz * pitch, start + length)
      source.connect(filter).connect(envelope(start, length, level, attack))
      source.start(start, Math.random() * (noise.duration - length), length)
    }

    function knock(offset: number, length: number, hz: number, endHz: number, level: number) {
      const start = now + offset
      const body = new OscillatorNode(context, { type: 'triangle' })
      body.frequency.setValueAtTime(hz * pitch, start)
      body.frequency.exponentialRampToValueAtTime(endHz * pitch, start + length * 0.37)
      body.connect(envelope(start, length, level, 0.002))
      body.start(start)
      body.stop(start + length)
    }

    function click(offset: number, hz: number, level: number) {
      rustle(offset, 0.043, hz, level)
      knock(offset, 0.059, hz * 0.51, hz * 0.43, level * 0.23)
    }

    function roller(offset: number, length: number) {
      rustle(offset, length, 620, 0.19, length * 0.45, 1260, 3)
      for (let i = 0; i < 16; i++) {
        const t = i / 16
        rustle(offset + t * length, 0.064, 410 + 190 * Math.sin(t * Math.PI), 0.12, 0.004)
      }
    }

    switch (cue) {
      case 'lightsOut':
        click(0, 1240, 0.38)
        knock(0, 0.36, 118, 46, 0.42)
        knock(0.011, 0.31, 233, 189, 0.11)
        click(0.058, 760, 0.17)
        rustle(0.03, 0.46, 243, 0.06, 0.01, 92)
        break
      case 'bulbFlicker':
        knock(0, 0.15, 123, 118, 0.034)
        rustle(0.01, 0.092, 3800, 0.058, 0.004, 1260)
        click(0.047, 2350, 0.041)
        break
      case 'bulbPop':
        rustle(0, 0.105, 4200, 0.39, 0.001, 820)
        knock(0, 0.18, 510, 91, 0.19)
        click(0.028, 2800, 0.13)
        break
      case 'bulbRestore':
        click(0, 1940, 0.1)
        knock(0.01, 0.54, 243, 240, 0.044)
        rustle(0, 0.36, 890, 0.072, 0.067, 1720)
        break
      case 'deskButtonPress':
        click(0, 3120, 0.21)
        knock(0.006, 0.088, 375, 181, 0.09)
        knock(0.14, 0.54, 641, 635, 0.037)
        knock(0.25, 0.71, 492, 488, 0.025)
        break
      case 'ladderSet':
      case 'ladderFold':
      case 'ladderStep': {
        const step = cue === 'ladderStep'
        const ring = cue === 'ladderFold' ? 841 : 616
        click(0, 1630, step ? 0.12 : 0.2)
        knock(0.012, 0.24, 190, 78, 0.116)
        knock(0.021, 0.43, ring, ring * 0.99, step ? 0.032 : 0.066)
        if (!step) click(0.096, 2940, 0.14)
        break
      }
      case 'bulbRemove':
      case 'bulbInstall':
        click(0, 3270, 0.145)
        click(0.052, 1920, 0.119)
        knock(0.024, 0.36, 1260, 1252, cue === 'bulbRemove' ? 0.028 : 0.049)
        break
      case 'povWhoosh':
        rustle(0, 0.87, 211, 0.31, 0.59, 1220, 0.54)
        rustle(0.19, 0.66, 640, 0.115, 0.37, 185)
        break
      case 'povStartle':
        rustle(0, 0.41, 820, 0.29, 0.074, 2320, 1.17)
        rustle(0.034, 0.39, 286, 0.27, 0.103, 715, 12)
        break
      case 'janitorFootstep':
        rustle(0, 0.28, 735, 0.092, 0.05, 325)
        knock(0.081, 0.23, 124, 62, 0.071)
        break
      case 'womanFootstep':
        click(0, 1220, 0.051)
        knock(0.015, 0.17, 175, 91, 0.051)
        rustle(0.08, 0.123, 645, 0.075)
        break
      case 'suitFootstep':
        knock(0, 0.18, 181, 85, 0.08)
        click(0, 1720, 0.088)
        click(0.068, 872, 0.046)
        break
      case 'cartRoll':
        rustle(0, 0.52, 264, 0.214, 0.168, 391, 1.83)
        for (let i = 0; i < 5; i++) knock(i * 0.074, 0.09, 143, 83, 0.026)
        click(0.2, 1390, 0.032)
        break
      case 'broomSweep':
        rustle(0, 0.67, 1060, 0.164, 0.263, 4130)
        rustle(0.12, 0.54, 3820, 0.072, 0.182, 1240)
        rustle(0.4, 0.17, 720, 0.103)
        break
      case 'dustpanSet':
      case 'dustpanClose':
        click(0, 1810, 0.11)
        knock(0.015, 0.27, 432, 389, 0.046)
        knock(0.032, 0.18, 225, cue === 'dustpanSet' ? 89 : 166, 0.068)
        break
      case 'deskBayOpen':
      case 'deskBayClose':
        rustle(0, 0.65, 416, 0.25, 0.264, 815)
        click(0.56, 1340, 0.14)
        knock(0.58, 0.25, 164, cue === 'deskBayOpen' ? 124 : 83, 0.096)
        break
      case 'paperReamLoad':
      case 'paperStackDrop':
        rustle(0, 0.24, 642, 0.34)
        rustle(0.02, 0.39, 2610, 0.116, 0.059, 830)
        knock(0.008, 0.22, 156, cue === 'paperReamLoad' ? 81 : 107, 0.125)
        break
      case 'fingerTap':
        knock(0, 0.104, 362, 207, 0.047)
        click(0, 1470, 0.049)
        break
      case 'paperCrush':
        for (let i = 0; i < 9; i++) {
          rustle(i * 0.014, 0.084, 2400 + Math.random() * 3500, 0.2)
        }
        knock(0.054, 0.098, 270, 130, 0.084)
        break
      case 'paperKick':
        click(0, 3100, 0.132)
        rustle(0.008, 0.19, 4200, 0.19, 0.012, 1220)
        rustle(0.12, 0.53, 960, 0.14, 0.057, 3400)
        break
      case 'wireRattle':
        for (const t of [0, 0.2, 0.45, 0.71, 0.92]) {
          click(t, 3850, 0.096)
          knock(t, 0.32, 1380, 1352, 0.029)
          knock(t + 0.025, 0.25, 2160, 2130, 0.021)
        }
        break
      case 'paperFold':
        rustle(0, 0.27, 1400, 0.23, 0.085, 4700)
        rustle(0.09, 0.16, 3500, 0.17, 0.035, 1750)
        click(0.15, 2960, 0.066)
        break
      case 'paperWhoosh':
        rustle(0, 0.57, 570, 0.32, 0.105, 2600)
        rustle(0.12, 0.47, 3100, 0.09, 0.06, 650)
        break
      case 'frameNudge':
        click(0, 1180, 0.095)
        knock(0.03, 0.14, 280, 217, 0.034)
        break
      case 'paperFeedStart':
        click(0, 1580, 0.12)
        roller(0.02, 0.48)
        rustle(0.09, 0.51, 3200, 0.095, 0.16, 1800)
        break
      case 'paperFlop':
        rustle(0, 0.16, 670, 0.28)
        rustle(0.038, 0.14, 2270, 0.09)
        break
      case 'paperSlide':
        rustle(0, 0.84, 2200, 0.12, 0.32, 4500)
        rustle(0.21, 0.59, 980, 0.14, 0.27, 780)
        break
      case 'paperFileOut':
        rustle(0, 0.59, 3800, 0.12, 0.18, 1600)
        roller(0.22, 0.68)
        click(0.91, 1210, 0.09)
        break
      case 'drawerOpen':
      case 'drawerClose':
        rustle(0, 0.59, 480, 0.28, 0.29, 930)
        for (const t of [0.04, 0.14, 0.21, 0.32, 0.39, 0.46]) {
          click(t, 1700 + Math.random() * 1200, 0.054)
        }
        click(0.54, 1870, 0.27)
        knock(0.55, 0.29, 164, cue === 'drawerOpen' ? 122 : 81, 0.16)
        knock(0.56, 0.33, 429, 408, 0.041)
        break
      case 'inkPadOpen':
      case 'inkPadClose':
        click(0, 3900, 0.16)
        click(0.025, cue === 'inkPadOpen' ? 2840 : 1650, 0.19)
        break
      case 'stampInkPress':
        if (active === 'stampConfession') {
          click(0, 1650, 0.13)
          click(0.1, 3270, 0.088)
          break
        }
        click(0, 2050, 0.24)
        rustle(0.012, 0.25, 970, 0.25, 0.042, 340)
        knock(0.06, 0.12, 226, 120, 0.065)
        click(0.21, 3180, 0.12)
        break
      case 'stampPaperThud':
      case 'deskStampHit':
        click(0, 2480, 0.32)
        rustle(0.019, 0.19, 690, 0.49)
        knock(0.021, 0.28, 171, 71, 0.32)
        click(0.052, 1420, 0.28)
        if (cue === 'deskStampHit') {
          knock(0.024, 0.54, 368, 341, 0.12)
          knock(0.025, 0.37, 803, 782, 0.051)
        }
        click(0.195, 3100, 0.14)
        break
      case 'foreheadStampHit':
        rustle(0, 0.14, 1120, 0.34)
        knock(0, 0.17, 245, 89, 0.21)
        click(0.075, 3010, 0.24)
        break
      case 'foreheadDeskThud':
        rustle(0, 0.22, 418, 0.55)
        knock(0, 0.45, 126, 54, 0.36)
        knock(0.017, 0.31, 264, 229, 0.082)
        break
      case 'clockTick':
        output = clock
        click(0, 3340, 0.051)
        click(0.018, 2050, 0.028)
        break
      case 'clockSnapBack':
      case 'clockSnapForward':
        output = clock
        click(0, 1750, 0.32)
        click(0.042, 2900, 0.22)
        knock(0.063, 0.24, 410, 293, 0.11)
        click(0.098, cue === 'clockSnapBack' ? 1150 : 2540, 0.24)
        break
      case 'chairCreak':
        rustle(0, 0.61, 370, 0.33, 0.18, 670, 13)
        rustle(0.21, 0.39, 1050, 0.17, 0.09, 620, 18)
        break
      case 'chairRoll':
        stomping = false
        rustle(0, 0.82, 210, 0.48, 0.38, 325)
        for (let i = 0; i < 9; i++) knock(i * 0.085, 0.09, 144, 79, 0.04)
        break
      case 'footstep':
        if (stomping) {
          knock(0, 0.28, 155, 53, 0.105)
          click(0.012, 1360, 0.092)
        }
        knock(0, 0.24, 123, 62, 0.13)
        rustle(0, 0.17, 410, 0.21)
        rustle(0.078, 0.14, 1440, 0.09)
        break
      case 'cupDispense':
        rustle(0, 0.25, 3400, 0.19, 0.082)
        click(0.11, 2360, 0.24)
        knock(0.13, 0.13, 620, 370, 0.065)
        break
      case 'waterPour':
        stream = context.createGain()
        stream.connect(room)
        output = stream
        for (let i = 0; i < 35; i++) {
          const hz = 700 + i * 23 + Math.random() * 320
          rustle(i * 0.05, 0.19, hz, 0.13, 0.034, hz * 1.7, 3)
        }
        break
      case 'coolerAngry':
        stomping = true
        stream?.gain.setTargetAtTime(0, now, 0.019)
        break
      case 'coolerGlug':
        knock(0, 0.26, 92, 201, 0.17)
        rustle(0, 0.28, 430, 0.28, 0.021, 840)
        knock(0.188, 0.23, 134, 296, 0.12)
        rustle(0.19, 0.17, 720, 0.16)
        break
      case 'waterSip':
        rustle(0, 0.55, 1330, 0.18, 0.21, 3300, 3)
        knock(0.35, 0.083, 430, 232, 0.038)
        break
      case 'cupCrumple':
        for (let i = 0; i < 14; i++) {
          rustle(Math.random() * 0.16, 0.078, 980 + Math.random() * 4200, 0.19)
        }
        break
      case 'waterSplash':
        rustle(0, 0.35, 1560, 0.21, 0.026, 3900)
        for (let i = 0; i < 12; i++) {
          const hz = 490 + Math.random() * 1250
          const t = Math.random() * 0.32
          knock(t, 0.059, hz, hz * 1.68, 0.042)
          rustle(t, 0.073, hz * 2, 0.095)
        }
        break
      case 'cupDrop':
        for (const [t, level] of [
          [0, 0.12],
          [0.137, 0.07],
          [0.218, 0.038],
        ]) {
          rustle(t, 0.113, 2080, level)
          knock(t, 0.083, 610, 407, level * 0.34)
        }
        break
      case 'trashDeepSigh': {
        const breath = new BiquadFilterNode(context, { type: 'lowpass', Q: 0.4 })
        breath.frequency.setValueAtTime(1320, now)
        breath.frequency.exponentialRampToValueAtTime(390, now + 1.46)
        breath.connect(room)
        output = breath
        rustle(0, 1.62, 530, 0.37, 0.29, 240, 1.7)
        rustle(0.13, 1.36, 950, 0.18, 0.26, 480)
        rustle(0.49, 1, 380, 0.21, 0.18, 166, 2.2)
        break
      }
      case 'trashPullOut':
      case 'trashPushBack': {
        const pull = cue === 'trashPullOut'
        const length = pull ? 0.91 : 0.72
        rustle(0, length, 820, 0.21, length * 0.38, 380)
        for (let i = 0; i < 14; i++) {
          const t = i / 14
          rustle(t * length, 0.105, 1650 + Math.random() * 870, 0.074 * Math.sin(t * Math.PI))
        }
        click(length, 1980, 0.064)
        knock(length, 0.53, 1370, 1352, pull ? 0.027 : 0.014)
        knock(length + 0.008, 0.34, 2160, 2142, pull ? 0.014 : 0.008)
        break
      }
      case 'trashPapersDump':
        rustle(0, 0.51, 1300, 0.21, 0.18, 510)
        for (let i = 0; i < 19; i++) {
          rustle(Math.random() * 0.41, 0.092, 1350 + Math.random() * 3800, 0.13)
        }
        rustle(0.33, 0.31, 486, 0.47)
        knock(0.33, 0.25, 172, 70, 0.19)
        knock(0.34, 0.25, 1360, 1320, 0.014)
        break
      case 'sigh':
        rustle(0, 1.04, 740, 0.19, 0.22, 390, 1.6)
        rustle(0.07, 0.92, 2100, 0.064, 0.19, 1100)
        break
      case 'posterGlance':
      case 'cameraStareStart':
      case 'cameraStareEnd':
        rustle(0, 0.34, 1150, 0.058, 0.11, 720)
        break
    }
  }
}
