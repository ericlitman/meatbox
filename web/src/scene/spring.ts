import { emitCue, type Cue } from './cues'

export function spring(frequency: number, damping: number) {
  let position = 0
  let velocity = 0
  return {
    update(target: number, dt: number) {
      velocity +=
        (frequency ** 2 * (target - position) - 2 * damping * frequency * velocity) * dt
      position += velocity * dt
    },
    kick(impulse: number) {
      velocity += impulse
    },
    value: () => position,
    velocity: () => velocity,
  }
}

export function createSound() {
  const spoken = new Map<Cue, number>()
  let time = 0
  return {
    update(dt: number) {
      time += dt
    },
    play(cue: Cue, gap: number) {
      if (time - (spoken.get(cue) ?? -Infinity) < gap) return
      spoken.set(cue, time)
      emitCue(cue)
    },
  }
}

export type Sound = ReturnType<typeof createSound>['play']
