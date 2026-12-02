// The live marks' clock host for the HarmonyOS app: the rules of the page's clock
// (avatar/live.js in ds-bot) without a page. Frames come from timers (a later port can
// move them to vsync), idle time for building models is left out (the clock then builds
// a slice a frame apart), and the app layer brings the rest: setShown when the app
// comes and goes, noteInput when someone touches it.

import { Clock, type Host, type Signals } from './clock'

let current: Signals | null = null
let shown = true

export const host: Host = {
  now: () => Date.now(),
  frame: fn => setTimeout(fn, 16),
  cancelFrame: handle => clearTimeout(handle as number),
  after: (fn, ms) => setTimeout(fn, ms),
  cancel: handle => clearTimeout(handle as number),
  listen(signals) {
    current = signals
    signals.shown(shown)
    return () => { if (current === signals) current = null }
  },
}

export const avatarClock = new Clock(host)

// Marks come alive at rest (blinks, glances, fidgets, dozing) at the lively motion
// level, as the desktop bot does; a later port can expose this as a setting.
avatarClock.setPrefs({ motion: 'lively' })

// The app came to the front (true) or left it (false); the ability lifecycle calls this.
export function setShown(on: boolean): void {
  shown = on
  current?.shown(on)
}

// Someone touched the app; the app layer calls this on any user interaction.
export function noteInput(): void {
  current?.input()
}
