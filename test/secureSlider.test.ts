// The secure send screen's slider (SPEC 7.13): its look may change, how a slide is decided may not.
// 14 Dec 2026: a soft band crosses the words while the slider waits, and the handle's arrow turns into a tick over
// the last stretch. Both are drawing only. These tests pin the touch handling on iPhone and Android byte for byte:
// changing it is a security change that needs its own read, and then new fingerprints here.

import assert from 'node:assert/strict';
import { createHash } from 'node:crypto';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';

const swift = readFileSync(new URL('../ios/SecureSendScreen.swift', import.meta.url), 'utf8');
const kotlin = readFileSync(new URL('../android/src/main/java/app/foxsafe/walletcore/SecureSendScreen.kt', import.meta.url), 'utf8');
const sha = (s: string) => createHash('sha256').update(s).digest('hex');
const between = (s: string, from: string, to: string, last = false) => {
  const a = s.indexOf(from);
  const b = last ? s.lastIndexOf(to) : s.indexOf(to, a);
  assert.ok(a >= 0 && b > a, `markers not found: ${from.slice(0, 30)}`);
  return s.slice(a, b);
};

test('iPhone: the drag gesture and the VoiceOver action are byte for byte as before the new look', () => {
  const gesture = between(swift, '      .gesture(\n        DragGesture(minimumDistance: 0)', '    .frame(height: height)\n    .opacity(enabled ? 1 : 0.45)');
  assert.equal(sha(gesture), '21a0eea8a69cc8dcfccb7db57203350a159f603aca899e972b106a6b53368075');
  assert.ok(swift.includes('    .accessibilityAction { if enabled && !fired { fired = true; onSlide() } }'));
  assert.ok(swift.includes('  private let doneAt: CGFloat = 0.8'));
  // onSlide is called from the gesture and the VoiceOver action only.
  assert.equal((between(swift, 'struct SlideToSend: View {', 'private struct SlideShine: View {').match(/onSlide\(\)/g) ?? []).length, 2);
});

test('Android: the touch handling and the TalkBack click are byte for byte as before the new look', () => {
  const touch = between(kotlin, '    @SuppressLint("ClickableViewAccessibility")\n    override fun onTouchEvent', '  }\n}', true);
  assert.equal(sha(touch), 'b21029dd721fbc0fad4403950b620d0f0380f329e939c9575ff770a30c660931');
  const init = between(kotlin, '    init {\n      contentDescription = label', '    private fun knob()');
  assert.equal(sha(init), '186ef293b8d7063c22e9013fe2e32a8b0ebb5eeeb46e108d6bb2a35b2d5da89c');
  assert.ok(kotlin.includes("      set(v) { field = v; alpha = if (v) 1f else 0.45f; invalidate() }"));
  // The touch handling's own "far enough" and the one the tick is drawn from are the same number.
  assert.ok(touch.includes('offset >= m * 0.8f'));
  assert.ok(kotlin.includes('    private val doneAt = 0.8f'));
});

test('the shine shows only while the slide can happen, takes no touches and is hidden from screen readers', () => {
  // iPhone
  assert.ok(swift.includes('.overlay(SlideShine(label: label, on: enabled && !fired))'));
  const shine = between(swift, 'private struct SlideShine: View {', 'private struct SlideShineBand: GeometryEffect {');
  assert.ok(shine.includes('if on && !reduceMotion {'));
  assert.ok(shine.includes('.allowsHitTesting(false)') && shine.includes('.accessibilityHidden(true)') && shine.includes('.clipped()'));
  assert.ok(!/onSlide|fired\s*=|DragGesture|offset\s*=/.test(shine));
  // Android: drawn inside onDraw only, under the same conditions, clipped to the track.
  const draw = between(kotlin, '    override fun onDraw(canvas: Canvas) {', '    private companion object {');
  assert.ok(draw.includes('if (enabledToSend && !done && labelAlpha > 0f && android.animation.ValueAnimator.areAnimatorsEnabled()) {'));
  assert.ok(draw.includes('canvas.clipRect(bx.coerceAtLeast(0f), 0f, (bx + band).coerceAtMost(w), h)'));
  assert.ok(!/onSlide|done\s*=|offset\s*=|enabledToSend\s*=/.test(draw));
  // While the band rests it does not redraw every frame: it wakes when the next cycle starts.
  assert.ok(draw.includes('postInvalidateDelayed(SHINE_CYCLE_MS - at)'));
});

test('the iPhone file still ends with its glass shape and colour helpers (an edit once cut them off)', () => {
  assert.ok(swift.includes('GlassShape: View') || swift.includes('struct GlassShape'));
  assert.ok(swift.includes('init(hex:') || swift.includes('init?(hex:'));
});

test('the tick is drawn from the handle\'s place and the gesture\'s own doneAt, in the arrow\'s colour', () => {
  assert.ok(swift.includes('.overlay(Image(systemName: "checkmark").font(.system(size: 20, weight: .semibold)).foregroundColor(Color(.systemBackground)).opacity(Self.tickShare(p, doneAt)))'));
  assert.ok(kotlin.includes('val tick = tickShare(p, doneAt)'));
  assert.ok(kotlin.includes('paint.color = arrowColor; paint.textSize = dp(context, 22f)'));
  // The same sum on both: nothing up to doneAt, everything at the end.
  const share = (p: number, doneAt: number) => Math.min(Math.max((p - doneAt) / Math.max(0.0001, 1 - doneAt), 0), 1);
  assert.equal(share(0.5, 0.8), 0);
  assert.equal(share(0.8, 0.8), 0);
  assert.ok(Math.abs(share(0.9, 0.8) - 0.5) < 1e-9);
  assert.equal(share(1, 0.8), 1);
  assert.ok(swift.includes('min(max((p - doneAt) / max(0.0001, 1 - doneAt), 0), 1)'));
  assert.ok(kotlin.includes('((p - doneAt) / (1f - doneAt).coerceAtLeast(0.0001f)).coerceIn(0f, 1f)'));
});
