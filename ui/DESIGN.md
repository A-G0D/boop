# Boop design language

Boop is the Tandem voice agent: a pill that drops out of the notch, a rabbit that reacts, a chat that grows beneath it.
Source of truth for values: `TandemApp/Sources/Tandem/DesignTokens.swift`. This document says why and how; that file says how much.
If they disagree, fix both in the same change.

Basis: the shipping views (IslandView, OverlayView, ChatView, ChatListView, LiveStatus, RichText, TraceView, VoiceIcon, Mascot*),
`Theme.swift` (tokens carried over from Tandem Studio's DESIGN.md), and the owner's taste notes: no vibecoded slop, monochrome
liquid glass, screenshot-verified. NotchHub/TandemDock was checked for consistency: it is a boringNotch fork using system
materials and SF Symbols, and it has no token file of its own beyond a status-colour helper (`PanelMetricColor`, light/dark
pairs). It gives no rules to inherit, so Boop's tokens stand alone; the one thing to keep aligned is that Boop's pill sits in
the same notch region and must not fight a TandemDock panel for it (see Components, Pill).

---

## 1. Principles

1. **Quiet by default.** The pill is a small dark glass object. It earns attention by what it says, not by decoration.
2. **Monochrome, shape tells state.** Listening, thinking, speaking differ by glyph shape and motion, never by colour. One
   muted violet accent exists and is used in three places only (section 2).
3. **Glass is a material, not a style.** One layer of glass per surface. Nothing inside the glass blurs, glows or casts a shadow.
4. **Text is the interface.** Messages, one status line, and hairlines. No avatars, no badges, no icon tiles, no emoji.
5. **Honest state.** What was heard is shown as heard; what was cut off is shown as not heard; what is a tool is shown as a
   tool. The UI never implies something happened that did not.
6. **Motion is information.** Something moves because something changed (the pill grew, a reply is arriving). Idle surfaces
   are still, except the mascot, which is the one place allowed to be alive.
7. **Keep the made-by-hand feel.** The rabbit and the micro-copy are the personality. Do not "clean up" into a generic assistant
   look; do not subtract until it is soulless (owner feedback, 2026-10-11). Restraint comes from fewer things, each one cared for.
8. **No AI tells.** No sparkles, gradient tiles, glow, uppercase tracked labels, saturated primaries, colored status badges,
   sentence-ending exclamation marks, or "As an AI".

## 2. Color

Dark glass is the native look (the pill is always dark over any wallpaper). A light set exists for settings/setup windows and
Windows light mode. Tokens are alpha-on-glass so they adapt to what is behind.

| Token | Dark | Light | Use |
|---|---|---|---|
| text1 | white 93% | ink 92% | messages, status title |
| text2 | white 80% | ink 76% | secondary text, quiet buttons |
| text3 | white 70% | ink 68% | live (unfinalised) transcript, tertiary |
| text4 | white 62% | ink 62% | captions, timestamps, status detail, "Details" |
| fill | white 9% | black 6% | user bubble, selected row, pressed |
| fillSubtle | white 5% | black 3.5% | code block, details card, hover row |
| line | white 7% | black 8% | hairline on glass |
| lineStrong | white 12% | black 14% | quote bar, thumbnail edge |
| glassTint | #1A1A1C at 80% | #F7F7F9 at 78% | tint under Liquid Glass / acrylic |
| accent | #8B7CF0 | #6657D1 | focus ring, confirm default action, mascot ear-inner while listening |
| action / actionFg | #EDEDF0 / #3B3B3D | #171719 / #F7F7FA | send disc, primary button |
| danger | #FF736B | #B82120 | destructive confirm only |

Rules:
- Accent is never a fill behind text, never in a gradient, never on a status. If you want it somewhere else, the answer is no.
- Danger appears only in the confirm dialog for an action that deletes or sends outside the machine. No red for errors in
  chat; errors are plain sentences (section 10).
- Contrast is measured at the worst case: tint over a white wallpaper. text1 8.2:1, text2 about 6.6:1, text3 5.4:1, text4 4.7:1 (all
  pass AA 4.5:1 for body text). The accent over a white wallpaper is 2.7:1, which fails the 3:1 for UI components: always pair
  it with a 2 pt ring or an adjacent text label, never use it alone as the only signal.
- Existing `Theme.fg3` (0.58) and `Theme.fg4` (0.48) measure 4.3:1 and 3.5:1 in that worst case. They fail AA. Raise them.
- Screenshots: the owner reviews against a real wallpaper photo, not a flat backdrop. Check bright and dark wallpapers.

## 3. Typography

Inter, falling back to the system font. Sentence case everywhere. No uppercase labels, no letter-spacing tricks.

| Style | Size / line | Weight | Use |
|---|---|---|---|
| caption | 11 / 14 | 400 | timestamps, status detail, Details link |
| captionStrong | 11 / 14 | 500 | block labels ("Not heard, you spoke over me") |
| small | 12 / 16 | 400 | quiet buttons, fallbacks |
| bodySmall | 13 / 18 | 400 | dim blocks, tool lines, empty state |
| title | 13 / 18 | 500 | status title |
| body | 14 / 20 | 400 | messages |
| row | 14 / 20 | 500 | list rows, headings in rich text |
| mono | 12.5 / 18 | 400 | code (system monospaced) |

Two weights only (400, 500). Numbers in lists and timings use monospaced digits. Messages are selectable text. Never go under
11 pt. Respect the user's text-size setting on Windows (scale tokens, not layout).

## 4. Spacing, radii, size

4 pt grid: 2 / 4 / 6 / 8 / 12 / 16 / 20 / 24. Message column inset 20, reply field inset 16, message gap 12.

Radii (all `.continuous`, i.e. squircle): 1 tick, 10 chip, 12 block, 14 row, 16 card, 18 bubble, 32 pill, capsule for fields.
Concentric rule: an inner radius equals the outer radius minus the padding between them (a 16 card inside a 32 pill with 16 of
padding is 16, correct; a 32 inside a 32 is wrong).

Sizes: pill 460 wide, body grows to 360 then scrolls. Mascot 44 in the pill, 58 at rest. Status glyph 14. Voice icon 28.
Pointer targets at least 28 pt (44 on touch).

## 5. Glass and material

- One glass layer per surface: pill, expanded chat, dialogs. Never glass on glass: cards inside the pill use `fillSubtle` + a
  `line` hairline, not another blur.
- macOS 26+: system Liquid Glass (`glassEffect`) with `glassTint`, plus a 1 pt `line` stroke. Earlier macOS: ultraThinMaterial,
  the tint, a `lineStrong` stroke. Both go through the one `tandemGlass` modifier; do not hand-roll a third.
- Shadow: one, on floating surfaces only: black 30%, blur 18, y 8. No inner shadow, no glow, no coloured shadow.
- The tint is dense (80%) on purpose: a bright page behind must not wash the text out. Do not lower it to look more "glassy".
- Scroll edges: a 34 pt fade mask at the top of the message list instead of a divider.
- No gradients anywhere except that edge mask. No noise, no grain.

## 6. Motion

Principles: respond to a change, never decorate; arrive slower than you leave; one thing moves at a time.

| Moment | Curve | Notes |
|---|---|---|
| Pill pops out of the notch | spring 0.52 / 0.72 | scales from the notch, content fades in after 42% |
| Pill to expanded chat (morph) | spring 0.55 / 0.80 | width and height lerp, content clipped to shape |
| Pill grows with the conversation | spring 0.50 / 0.80 | |
| Chats/Back, Details open | spring 0.42 / 0.86 | details also offset 6 pt and fade |
| Input appears, width follows text | spring 0.38 / 0.82 | |
| "Copied", toggles | spring 0.30 / 0.90 | revert after 1.4 s |
| Layer swap (island/chat/overlay) | ease-out 0.16 s | |
| Status title cross-fade | ease-out 0.18 s | |
| Hover | ease-out 0.12 s | |
| Dismiss | ease-in 0.14 s | faster than arrival |

Ambient loops: listening pulse 1.4 s, thinking dots (phase-offset), tool spinner 0.9 s per turn, streaming mark about 1.5 s. Status
loops render at 30 fps; the mascot and voice icon at 60.

Must animate: pill size, status change, reply arriving, mascot, voice level.
Must not animate: text content of messages (no typewriter fade per character beyond the live stream), list reordering,
timestamps, colours (no colour pulses), anything while the user is typing in the reply field, the accent.
No bounce on utilitarian controls. Overshoot is allowed on the pill and the mascot only.

Reduce Motion: springs become a 0.12 s fade; loops become a static glyph; the mascot holds a neutral pose and changes pose with
a cross-fade only; no pop-out scaling, the pill fades in. (Not implemented today, see Deviations.)

## 7. Iconography

- The rabbit is the only illustration. It is a white pebble with ears, drawn in code; it stays a single flat colour with an ink
  face. No outlines added by other components, no mascot stickers on buttons.
- Glyphs: SF Symbols on macOS, regular or medium weight, sized text minus 3 pt, tinted text2. On Windows use Segoe Fluent
  Icons for the same meanings (see section 12). One style per surface: never mix filled and outlined except where state
  requires it (speaking is filled, notHeard is outlined).
- The voice icon is the audio-lines glyph that morphs to a loader; it is the only animated icon besides the status glyph.
- No emoji in UI or in the assistant's own copy.

## 8. Voice and state language

One status line: glyph, title (13/500), optional detail (11, text4). Plus, with the router on, the active chat name under it.
The mascot and the voice icon change in step with it.

| State | Glyph | Title / detail | Mascot | Voice icon | Notes |
|---|---|---|---|---|---|
| idle | none | blank | rests, blinks | still | pill closes after the follow-up window |
| listening | pulse ring (1.4 s) | "Listening" | attentive, ear-inner accent | live bars from mic level | |
| hearing | pulse ring | "Hearing you" | leans in | bars | live transcript shown dim (text3) as a draft bubble |
| thinking | three dots | "Thinking" / "Taking a closer look" | thinking cue | loader | |
| tool | arc spinner | what it is doing in plain words / "Tool running" | working, searching, reading, typing cues | loader | show the verb, not the tool id |
| writing | text.alignleft | "Writing" / "Text on screen" | typing | still | |
| speaking | speaker, variable colour | "Speaking" / "Also on screen" or "Voice only, not shown" | mouth follows level | bars from output level | |
| interrupted | hand.raised.fill | "Interrupted" / "Listening to you" | startled, then listening | bars | what was cut off becomes a heard / not-heard block |
| notHeard | questionmark.circle | "Didn't catch that" / "Try again, or type below" | confused | still | |
| confirming | return (static) | "Waiting for your yes" / the thing being confirmed | curious, still | bars | a question is waiting; nothing loops |

Rules: states change at most once per 150 ms (debounce flicker); a state never shows for under 250 ms unless it is an error;
the title never contains a tool id or a path; the detail is one short line.

## 9. Components

### Pill (collapsed conversation)
460 wide, radius 32, glass, one shadow. Row: mascot 44 left, status line, quiet "Chats" text button, voice icon 28 right.
Reply field below. Drops from the notch with the spring in section 6; it must not cover the notch itself or a TandemDock panel
that is open: if one is, the pill appears below it, not over it.

### Expanded chat
Same shape grown to the cap (360 body), then scrolls. Never a separate window feel: it is the pill, bigger. Chats list replaces the
body in place with the reveal spring; "Back" returns. Esc or a click outside closes; Esc inside Chats goes Back first.

### Status line
Section 8. Left aligned, one or two lines, truncated with an ellipsis, cross-fades at 0.18 s.

### Message bubble
User: right aligned, fill token, radius 18, 14 pt text, padding 14 / 9, min leading gap 70. Assistant: no bubble, plain
rich text on the glass, trailing gap 24, max measure about 62 characters. Timestamp centred, caption, only after a 15 minute gap.
Live user speech: same bubble, text3, 90% opacity, fades in at 0.2 s. Streaming reply ends in a 5 pt dot, pulsing at about 1.5 s.

### Heard / not-heard block
When a reply is cut off by a barge-in: what was heard stays normal text. Below it, a 2 pt `lineStrong` bar with a caption label
"Not heard, you spoke over me" (11/500, text4) and the cut-off words in 13 pt text4, at most three lines. If the words are unknown:
one line, "You spoke over me, so the rest wasn't heard." No colour, no strike-through, no icon.

### Tool chip (and Details)
Details is a quiet text link under a reply ("Details" / "Hide details"). Opened, it is a card: fillSubtle, radius 16, hairline,
padding 14 / 12, inside which: Thinking (dim italic, expandable), Steps (one line per tool: plain verb, subject in text4, duration
right aligned, tap for the result), Screenshots (radius 10 thumbnails, lineStrong edge, caption with display and time).
A tool chip never has a colour, an icon tile, or a status badge; a failed step says "Failed" in text, in the same weight.

### Confirm dialog
Today confirmation is spoken ("yes") and verified against what the user last said; there is no dialog. When one is needed
(typed mode, risky action, Windows): a card at the bottom of the pill, radius 16, fillSubtle, hairline. Line 1 (14/500): the
action in a plain sentence ("Delete 14 files in Downloads?"). Line 2 (12, text4): the consequence or scope. Two capsule buttons:
secondary "Cancel" (fill) left, primary on the right (action disc style; accent ring if default, danger text only for deletes or
external sends). Enter confirms only when the primary is focused; Esc cancels; the mascot is still, the status says "Waiting for your
yes". Spoken "yes" and "no" work and show the same result. Times out to Cancel after 30 s with a sentence saying so.

### Setup steps
First run: wake enrollment (20 takes), then permissions (microphone, Screen Recording, Automation), then voice choice. One step
visible at a time, in the pill or a plain window, as: step title (14/500), one sentence of why (13, text4), the action, a quiet
"Skip" if skippable, and "Step 2 of 4" in caption. No progress bar, no confetti, no checkmark animation beyond a 0.3 s fade. A
permission step shows exactly what macOS or Windows will ask for, and what is lost if refused. Re-runnable from Settings.

### Settings
A plain window (light or dark by system), grouped lists, 13 pt rows, row height 36, radius 14 groups on fillSubtle, hairline
separators. Controls are native (toggle, popup, slider). Order: Voice, Wake word, Chats and history, Privacy (what leaves the
machine, what is stored), Shortcuts, About. Each setting has one line of explanation in caption. No emoji, no icons per row
except where a glyph is the setting (mic input level).

### Reply field
Capsule, fillSubtle, placeholder "Speak, or type here" (typing ready) or "Reply". Send is a near-white disc with a dark arrow;
disabled state is fill, not hidden.

## 10. Copy

Plain, short, first person where Boop speaks, never cute twice. Sentence case. No exclamation marks, no "Oops", no "Sorry for
the inconvenience", no emoji.
- Say what happened and what to do: "Didn't catch that. Try again, or type below."
- Errors: "I couldn't reach the voice server. Typing still works." Never a code, never a stack trace in chat.
- Permissions: "Boop needs Screen Recording to read your screen. Open System Settings."
- Empty state: "Nothing here yet. Say “hey tandem” or type below." (keep it; it is the right register).
- Buttons are verbs: "Open settings", "Cancel", "Delete 14 files".
- Typographic apostrophes and quotes (’, “ ”); en dashes none; no em dashes in UI copy.
- The model's own replies follow the same register through the prompt; the UI never rewrites them.

## 11. Accessibility

- Contrast: section 2. Check every new text/background pair over a white and a black wallpaper.
- Reduce Motion: section 6. Also stop the mascot's idle motion and the pill's overshoot.
- Reduce Transparency: replace glass with the opaque tint (dark #1A1A1C, light #F7F7F9) and keep the hairline.
- Increase Contrast: use lineStrong for hairlines and text2 for captions.
- Keyboard: the whole pill is reachable. Esc closes (Back first in Chats), Return sends, Up arrow recalls, Tab moves
  reply field, Chats, voice icon, message actions; focus ring is a 2 pt accent ring with a 2 pt gap, never removed.
- Screen readers: the status line is an accessibility live region (polite), updated on state change, reading "Listening",
  "Speaking" etc. Messages are read in order with role ("You", "Boop"). The mascot and decorative loops are hidden. The not-heard
  block reads as "Cut off. Not heard:" plus the words.
- Never convey state by colour alone (already the rule). Voice-only mode must have a visible text equivalent of every state.
- Targets 28 pt minimum, 44 on touch. Dynamic Type / text scaling: layout grows, the pill height cap scrolls.

## 12. Windows adaptation

Same tokens, platform materials. Window: a topmost, borderless, non-activating window under the camera cutout or top-centre
(no notch on most PCs): the same pill, 8 px below the screen top, dropping from the top edge. Material: acrylic (or Mica Alt)
behind the same tint, 1 px `line` stroke, same radii (Windows 11 rounds its own windows at 8; ours stays 32 on purpose, it is an
object, not a window). Font: Inter bundled, Segoe UI Variable fallback. Icons: Segoe Fluent Icons for the same meanings (mic, volume, hand, help); the pulse ring, dots and arc spinner are drawn, not font glyphs, so they are identical on both platforms. Shortcuts use Ctrl, not Cmd. Respect
Windows "Transparency effects" and "Animation effects" (equivalents of Reduce Transparency/Motion) and high-contrast themes (drop
glass, use system colours). Tray icon instead of menu bar. The rabbit's runtime is the open decision (see the cost study); the
UI around it is the same either way.

## 13. Deviations in the current views (not fixed here)

| Where | Deviation | Token |
|---|---|---|
| Theme.swift | fg3 0.58 and fg4 0.48 fail AA in the worst case | text3 0.70, text4 0.62 |
| OverlayView:101 | `Color(white: 0.30)` bubble fill is an untokened grey | fill |
| OverlayView:145, 164 | placeholder `Color.white.opacity(0.7)`, field `Color.white.opacity(0.08)` | text2 / fillSubtle |
| RichText:87, 149 | inline code `white 0.09`, code block `white 0.05` | fill, fillSubtle |
| TraceView:58 | `white 0.045` card | fillSubtle (0.05) |
| Springs everywhere | inline `(response, damping)` literals, 9 distinct pairs | Motion.* |
| Radii | literals 32/18/16/14/12/10/1 are consistent with the scale, but not named | Radius.* |
| Reduce Motion | not honoured by any view (no `accessibilityReduceMotion`) | animation(_:reduceMotion:) |
| Reduce Transparency | not honoured | section 11 |
| Accessibility | Mascot, VoiceIcon, StreamingMark hidden (correct); status line has no live region, bubbles have no role labels | section 11 |
| Fonts | `.system(size: size - 3)` in StatusGlyph and chat icon; Theme.ui falls back unevenly (RichText checks Inter, Theme.ui does not) | Typography.Spec.font |
| Mascot ink/pebble | private constants in Mascot.swift | Colors.mascotInk/Body |
| Confirm, setup, settings | no UI yet; specified above | section 9 |
| Light mode | none; the pill is dark-only (fine) but settings must support light | section 2 |
| Pill vs TandemDock | no coordination rule exists in code | section 9, Pill |

## 14. Review checklist (use on every UI change)

1. Every colour, radius, size, spring and duration comes from `DesignTokens`; no new literal.
2. Monochrome: the only colour on screen is accent (focus, confirm default, ear-inner) or danger (destructive confirm).
3. No sparkles, gradients, glow, badges, avatars, icon tiles, emoji, uppercase labels.
4. One glass layer; no glass on glass; one shadow, only on floating surfaces.
5. Concentric radii; everything `.continuous`.
6. Status uses the section 8 table exactly; shape and motion differ, colour does not; copy matches.
7. Heard / not-heard and tool steps follow section 9 (plain verbs, no ids).
8. Contrast checked over a white and a black wallpaper (`DesignTokens.textContrastReport()` in DEBUG): all text at least 4.5:1.
9. Reduce Motion, Reduce Transparency, Increase Contrast, keyboard-only and VoiceOver passes done.
10. Screenshot taken in our own window over a real wallpaper (bright and dark), compared to the previous shot and to the
    reference; attached to the change. Never screenshot or draw on another app's window.
11. Copy: sentence case, no exclamation marks, says what happened and what to do.
12. Windows: nothing in the change depends on macOS-only material, symbols, or the notch.
