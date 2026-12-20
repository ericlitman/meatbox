export type Cue =
  | 'fingerTap'
  | 'clockWatch'
  | 'paperFold'
  | 'paperWhoosh'
  | 'airplaneVerdict'
  | 'stampWhisper'
  | 'chairWhee'
  | 'posterReply'
  | 'frameNudge'
  | 'paperFeedStart'
  | 'paperFlop'
  | 'paperSlide'
  | 'paperFileOut'
  | 'drawerOpen'
  | 'drawerClose'
  | 'inkPadOpen'
  | 'inkPadClose'
  | 'stampInkPress'
  | 'stampPaperThud'
  | 'clockTick'
  | 'clockSnapBack'
  | 'clockSnapForward'
  | 'chairCreak'
  | 'sigh'
  | 'cameraStareStart'
  | 'cameraStareWhisper'
  | 'cameraStareEnd'
  | 'foreheadStampHit'
  | 'deskStampHit'
  | 'spiralVocal'
  | 'chairRoll'
  | 'footstep'
  | 'cupDispense'
  | 'waterPour'
  | 'coolerGlug'
  | 'waterSip'
  | 'coolerAngry'
  | 'cupCrumple'
  | 'waterSplash'
  | 'cupDrop'
  | 'posterGlance'
  | 'foreheadDeskThud'
  | 'collapseVocal'
  | 'screamIntoHands'
  | 'regainComposure'
  | 'trashDeepSigh'
  | 'trashPullOut'
  | 'trashPapersDump'
  | 'trashPushBack'
  | 'trashWhisper'

type Listener = (cue: Cue) => void
const listeners = new Set<Listener>()

export function onCue(listener: Listener) {
  listeners.add(listener)
  return () => listeners.delete(listener)
}

export function emitCue(cue: Cue) {
  for (const listener of listeners) listener(cue)
}
