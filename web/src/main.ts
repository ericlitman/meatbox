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

const ANALYTICS_ORIGIN = 'https://meatbox.app'
if (import.meta.env.PROD && location.origin === ANALYTICS_ORIGIN && location.pathname === '/') {
  void import('posthog-js/dist/module.slim.no-external')
    .then(({ default: posthog }) => {
      posthog.init('phc_uEUz8WQBXmMnTVowkRJguFvgDo3XoYZqJmFaby8XJD38', {
        api_host: 'https://us.i.posthog.com',
        defaults: '2026-08-30',
        persistence: 'localStorage',
        person_profiles: 'never',
        capture_pageview: true,
        capture_pageleave: true,
        autocapture: false,
        capture_heatmaps: false,
        capture_dead_clicks: false,
        capture_exceptions: false,
        capture_performance: false,
        disable_session_recording: true,
        disable_surveys: true,
        disable_external_dependency_loading: true,
        disable_capture_url_hashes: true,
        save_campaign_params: false,
        mask_personal_data_properties: true,
        advanced_disable_flags: true,
        before_send: (event) => {
          if (!event.properties) return event
          event.properties = Object.fromEntries(
            Object.entries(event.properties).filter(
              ([name]) => name !== '$referrer' && !name.startsWith('$session_entry_'),
            ),
          )
          event.properties.$current_url = `${ANALYTICS_ORIGIN}/`
          return event
        },
        on_request_error: () => {},
      })
    })
    .catch(() => {})
}

await document.fonts.load('800 164px Archivo').catch(console.error)
createScene(document.querySelector('canvas')!, audio)
