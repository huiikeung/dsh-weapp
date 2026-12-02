// The bridge between the clock's LiveMark and the ArkUI view: one shared clock, frames
// the view can consume without touching the engine's untyped internals, the character
// defs and seeds a mark is made from, and the canvas painting for a frame's shapes.

import { LiveMark, type Picture } from './clock'
import { avatarClock } from './host'
import { drawShapes } from './render'
import { GRADIENTS, INKS, inkName, isHex } from './inks'
import { CONFETTI_INKS, MARGIN } from './stage'
import { fnv1a, hasShape, shapeOf } from './characters'
import { botState as rawBotState } from './mark-states'

export { avatarClock, noteInput, setShown } from './host'

export interface MarkLook {
  shape: string
  color: string
}

// A Bot's work mapped to its mark's state (mark-states.js botState): `activity` is the
// live-work kind ('thinking' | 'web-search' | 'working' | ... as the store names it).
export interface MarkStateInputs {
  running: boolean
  activity: string
  alert: boolean
  failed: boolean
  background: boolean
  replied: boolean
}

export function markStateOf(inputs: MarkStateInputs): string {
  return rawBotState(inputs.running, inputs.activity, inputs.alert, {
    failed: inputs.failed,
    background: inputs.background,
    replied: inputs.replied,
  })
}

// The store's live-work kind (BotStore.liveKind: thinking / web-search / web-read /
// image / working / switching-folder) mapped to a mark state the engine knows.
export function liveWorkState(kind: string): string {
  if (kind === 'thinking') {
    return 'thinking'
  }
  if (kind === 'web-search' || kind === 'web-read') {
    return 'searching'
  }
  return 'working'
}

// The engine seed for a Bot id: the same on every device (characters.js fnv1a).
export function seedOf(id: string): number {
  return fnv1a(id)
}

// A shape the live engine can turn, or null for a photo or an unknown shape.
export function characterDef(shape: string): object | null {
  return hasShape(shape) ? shapeOf(shape) : null
}

// A whole-box move of a mark with nothing to turn (a photo): x and y in percent of the
// mark's size, roll in degrees, about the origin FLAT_ORIGIN (stage.js).
export class MarkPose {
  readonly x: number
  readonly y: number
  readonly roll: number
  readonly sx: number
  readonly sy: number

  constructor(x: number, y: number, roll: number, sx: number, sy: number) {
    this.x = x
    this.y = y
    this.roll = roll
    this.sx = sx
    this.sy = sy
  }
}

// What one frame shows: the turned model's shapes (drawn on the canvas), the flat art
// moved as a whole (a photo), or nothing (the flat art at rest).
export class MarkFrame {
  readonly kind: 'shapes' | 'pose' | 'rest'
  readonly shapes: object | null
  readonly confetti: boolean
  readonly pose: MarkPose | null

  private constructor(kind: 'shapes' | 'pose' | 'rest', shapes: object | null, confetti: boolean, pose: MarkPose | null) {
    this.kind = kind
    this.shapes = shapes
    this.confetti = confetti
    this.pose = pose
  }

  static atRest(): MarkFrame {
    return new MarkFrame('rest', null, false, null)
  }

  static ofPose(pose: MarkPose): MarkFrame {
    return new MarkFrame('pose', null, false, pose)
  }

  static ofShapes(shapes: object, confetti: boolean): MarkFrame {
    return new MarkFrame('shapes', shapes, confetti, null)
  }
}

export interface BotMarkOptions {
  look: MarkLook
  // The shape's definition (characters.js shapeOf); null for a photo.
  def: object | null
  size: number
  seed: number
  live: boolean
  state: string
  // false: nothing to turn (a photo); the flat art moves as a whole.
  turns: boolean
  visible: boolean
  onFrame: (frame: MarkFrame) => void
}

// A live mark behind a clean, typed face: the app layer makes one, updates it as the
// chat changes, and draws the frames it hands back.
export class BotLiveMark {
  private readonly mark: LiveMark
  private readonly onFrame: (frame: MarkFrame) => void

  constructor(options: BotMarkOptions) {
    this.onFrame = options.onFrame
    this.mark = new LiveMark(avatarClock, {
      look: options.look,
      def: options.def,
      size: options.size,
      seed: options.seed,
      live: options.live,
      state: options.state,
      turns: options.turns,
      visible: options.visible,
      paint: (picture: Picture | null) => this.deliver(picture),
    })
  }

  private deliver(picture: Picture | null): void {
    if (picture === null) {
      this.onFrame(MarkFrame.atRest())
      return
    }
    if (picture.pose !== undefined) {
      const pose: MarkPose = new MarkPose(picture.pose.x, picture.pose.y, picture.pose.roll, picture.pose.sx, picture.pose.sy)
      this.onFrame(MarkFrame.ofPose(pose))
      return
    }
    const shapes: object = picture.shapes as object
    const accent = (shapes as { accent?: { kind?: string } }).accent
    this.onFrame(MarkFrame.ofShapes(shapes, accent?.kind === 'confetti'))
  }

  // A photo passes look=null so its mark keeps moving as a whole; a shape change passes
  // the new look together with its def.
  update(look: MarkLook | null, def: object | null, size: number, live: boolean, state: string): void {
    this.mark.update({
      look: look ?? undefined,
      def: def ?? undefined,
      size: size,
      live: live,
      state: state,
    })
  }

  setVisible(on: boolean): void {
    this.mark.setVisible(on)
  }

  redraw(): void {
    this.mark.redraw()
  }

  poke(): void {
    this.mark.act(engine => engine.poke())
  }

  pet(on: boolean, side: number): void {
    this.mark.act(engine => engine.pet(on, side))
  }

  destroy(): void {
    this.mark.destroy()
  }
}

// The body's paint, as on the desktop (avatar/live.js ink): a gradient lies over the
// 100-unit box, a hex color paints itself, a name stands for the theme's ink.
function inkPaint(ctx: CanvasRenderingContext2D, color: string, dark: boolean): string | CanvasGradient {
  const gradient = GRADIENTS[color]
  if (gradient) {
    const paint = ctx.createLinearGradient(18, 10, 78, 92)
    for (const [offset, stop] of gradient) paint.addColorStop(offset, stop)
    return paint
  }
  if (isHex(color)) return color
  return (INKS[inkName(color)] ?? INKS.gray)[dark ? 1 : 0]
}

// The colors a spin's confetti mixes with the body's own.
function confettiColors(dark: boolean): string[] {
  return CONFETTI_INKS.map(name => INKS[name][dark ? 1 : 0])
}

// Paint one frame's shapes on an ArkUI canvas. `canvasVp` is the canvas's layout size
// in vp (size * (1 + 2 * MARGIN)); the mark's own box is 100 units before scaling, so
// the drawing reaches past the mark on each side without being cut off.
export function drawMarkFrame(ctx: CanvasRenderingContext2D, frame: MarkFrame, color: string, dark: boolean, canvasVp: number): void {
  const scale = canvasVp / ((1 + MARGIN * 2) * 100)
  ctx.setTransform(1, 0, 0, 1, 0, 0)
  ctx.clearRect(0, 0, canvasVp, canvasVp)
  if (frame.kind !== 'shapes' || frame.shapes === null) return
  ctx.setTransform(scale, 0, 0, scale, MARGIN * 100 * scale, MARGIN * 100 * scale)
  drawShapes(ctx, frame.shapes, inkPaint(ctx, color, dark), frame.confetti ? confettiColors(dark) : undefined)
}
