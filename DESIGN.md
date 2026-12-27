# Meatbox decision cards

Meatbox is an Operate surface. Readers need to know what they are deciding, see the
consequences and inspect the evidence before they respond. Preserve the publisher’s wording.
Use short verbs for actions. Keep one primary action in reach.

## Type and layout

Use San Francisco. Use tabular figures for amounts, dates, counts and measurements.
Use monospaced text for code. Wrap long identifiers. Respect Dynamic Type and Reduce Motion.

| Role | Mac, pt | iOS |
| --- | --- | --- |
| Question and answer | 22 semibold | Title 2 semibold |
| Subject | 15 semibold | Headline |
| Body and action | 14 regular and semibold | Body regular and semibold |
| Option effect | 13.5 regular | Subheadline |
| Section | 13 semibold | Subheadline semibold |
| Metadata | 12 medium | Footnote medium |

Use a 4 pt rhythm. Allow 4–8 pt within related text, 12–16 pt inside groups and 16 pt
between Mac reader sections. Mac reader margins are 20 pt. Phone margins are 16 pt. Mac prose uses
the width of 66 zero glyphs. iOS prose grows to 620 pt. Stack terms at compact widths and
accessibility sizes. Use native scrolling for long decisions. Never shrink required terms.

The notch peek is 130 pt high for every request and status, so its controls stay under the
pointer. It is 396 pt wide on a flat display. Under a notch it is 48 pt wider than the notch and
at least 416 pt, which leaves at least 356 pt for text. The title takes one line and the summary up
to three with a tail ellipsis, both at full width with nothing beside them. The bottom row shows
the arrival time on the left. A permission card puts its semibold cap first, and only the time
truncates. The pager on the right has a previous arrow, a list glyph with “3 of 7” that opens the
Inbox, and a next arrow. Its chips are 24 pt high inside 28 pt targets and fill with Raised on
hover. Status peeks show only the list glyph there.

Measure the attached Mac reader once before opening. Ordinary cards are 620 pt wide and
320–680 pt high. Before and after reviews use one flipping image up to 800 pt wide on Mac, with
pair tabs that show after thumbnails and viewed checks. The Exceptions filter appears only when
attention is mixed. Mac cards can grow past 800 pt when the screen permits and shrink the image
before options leave the first view. Side by side remains available from the Mac Zoom menu. Inspect
fits the source to the Mac screen and supports pair navigation and arrow keys. iPhone Inspect opens
at 60% of source size or more and preserves zoom and position while flipping.
Other visual reviews are 840–1,104 pt wide and 480–800 pt high.
Cards with supplementary images, video or HTML briefs and ranking and rating cards
can grow to 820 pt high. Allow 280 pt per
comparison frame and 12 pt between frames. Include margins and ears. A declared brief
minimum can widen a card. Clamp the panel to the screen. Keep its frame through downloads,
draft restoration, disclosure changes and revision fetches. Measure again on a new visit,
reattachment or a change in usable width.

## Color

[DesignTokens](Sources/MeatboxCore/Inbox/DesignTokens.swift) defines the sRGB values for native
views and HTML. The attached notch stays pure black. Use one card well for fields, evidence
and grouped rows. A separator divides content. A control border identifies an input.

| Token | Attached | Dark | Light |
| --- | --- | --- | --- |
| Surface | #000000 | #1C1C20 | #FFFFFF |
| Card | #101012 | #25252A | #F3F3F5 |
| Raised | #1C1C22 | #323238 | #FFFFFF |
| Text | #F7F7FA | #F7F7FA | #1C1C20 |
| Detail | #C4C4CE | #C4C4CE | #404048 |
| Metadata | #B0B0BB | #B0B0BB | #52525A |
| Separator | #29292F | #44444C | #DADAE0 |
| Control border | #898995 | #898995 | #74747D |
| Accent | #B7A5FF | #B7A5FF | #634BC6 |
| Selection | #211C35 | #383052 | #EBE7FC |

Reserve accent for actions, links, focus and selection. Pair receipt green, warning amber
and error red with text and a symbol. Increase Contrast uses black or white for neutral
ink and outlines. Meet WCAG 2.2 AA with at least 4.5:1 for normal text, 3:1 for large text
and 3:1 for essential controls and focus indicators.

## Reading order

Start with the question and lead. Keep source identifiers on one row below the lead.
Put additional sources in a +N more menu. Expose full titles through the menu and
accessibility label. Keep revision changes, expiry, conflicts, risk, recovery and spending
terms visible. Start Background expanded on every card, open or closed. On open cards, put it
after the decision and its actions. Include it in the attached Mac card’s measured height.

| Composition | Primary content |
| --- | --- |
| Advisory choice | Ordered options, effects, recommendation, add-ons and note |
| Before and after | Paired frames, missing-source state, differences, marks and decision |
| Visual alternatives | Named candidates, comparison controls, selection, pins and note |
| HTML brief | Bounded preview, Expand and native answer controls |
| Permission and spending | Total cap, action, executor, vendor, payer, quantity, fees, retries, refusal outcome, expiry, project and confirmation |
| Open response | Suggested replies, required note, attachments and optional wrap-up |

Build checks, subsets, ranking, rating and artifacts keep their specialized controls.
On receipts, put Your answer and delivery immediately after the lead. Show supporting terms
from the verified revision. Distinguish an unconfirmed submission from authorization.

## Evidence and interaction

Use one selector for supplementary files. Reserve the decision controls first. Use remaining
space for a 150–320 pt preview on Mac or 240 pt on iOS. When space runs out, keep the
selector and Expand. On Mac and iOS, keep at least 200 pt for supplementary images, video,
HTML briefs and primary evidence in ranking and rating cards. Fit text and Markdown to
their content with a 64 pt minimum. Pin permission and build actions below the scrolling content.
Fit images without cropping. Show a loading state, the missing reason or Retry in the
same region. Preserve sample transcripts and blind labels.

Every image on every card opens and zooms the same way, whatever the kind of card and its state,
on Mac and iPhone. A click or tap opens the image large. An inline before and after image flips
instead and opens with Inspect. Every opened image has the magnifier capsule with Fit, 1:1, Zoom in
and Zoom out, plus pinch, drag, and a double-click or double-tap that switches between 2× and Fit.
Zoom in has no upper limit. A receipt keeps the inline zoom of the open card. The viewer never reads
the card’s state. Pins and marks still need an editable card. Blinded cards keep their neutral names.
Inbox rows, pair tabs and QR codes keep their own click.

Every video on every card has Expand, whatever the kind of card and its state, on Mac and iPhone. A
video shows at its own shape, uncropped: inline within the preview height, and as large as the
inspector allows when open. Both views share one playback, so position, play or pause, speed and sound
carry over both ways. Switching files or leaving the card pauses it. Rating and ranking clips keep
10-second skip and speed in both views. A tap on a paused inline clip places a note. The large view
places none. On iPhone in landscape an open video fills the safe area at its own shape, with the header
and controls over it. A tap hides or shows both. They hide during playback and stay with VoiceOver on.
Video has no zoom. Blinded cards show only neutral names. Audio has no Expand.

A redrawn After joins the same card. With two or more versions the switch reads Before | After 1 |
After 2 and scrolls sideways when it does not fit. The card opens on the newest After. Switching keeps
zoom, position and image height. Sent marks stay read-only on the version they were made on. Each
mark’s answer sits under the image, next to its number and note. An earlier version replaces the
choices with Go back and names the version that approval covers. Before and the newest After show the
choices, unless an earlier version is beside Before. A waiting card has Stop waiting.

In an HTML brief, a click or tap on an image shows it alone with the pins and boxes drawn on it.
The header reads All images, or Back when the brief has one image, then the figure caption or alt
text, the capsule and Done. All images and Escape return to the same scroll position. A second
Escape or Done closes the sheet. Links, buttons, form controls and images that the brief’s own
script handles keep their click.

Render briefs on WebKit’s opaque canvas. Give unstyled semantic briefs every host variable,
`color-scheme`, and `:where(:root)` canvas and ink defaults (`background-color: var(--card)` and
`color: var(--ink)`) in `@layer meatbox-tokens`, plus the semantic defaults in `@layer meatbox-base`
for metrics, tables, badges, timelines and controls. Leave styled briefs and authored artwork
untouched unless `<head>` declares `<meta name="meatbox-theme" content="tokens">` (host tokens and
root canvas/ink defaults only) or `<meta name="meatbox-theme" content="tokens base">` (host tokens
plus `@layer meatbox-base`). Because Meatbox prepends its stylesheet before author styles, both
unlayered author rules and author `@layer` rules override `@layer meatbox-tokens` and
`@layer meatbox-base`; treat `meatbox-tokens` and `meatbox-base` as reserved layer names. Set a
full-viewport background override on `html` (not only `body`) so the root canvas matches across
scrolling and margins. If an opted-in brief overrides a surface or ink with a literal color or
redefines a color token, pair both text and background so contrast holds across attached, dark and
light surfaces—for example, `html { background: #181a1f; color: #f5f7fa; }`.

On iOS, render HTML briefs directly, even when the publisher prefers desktop review. Keep the
200–240 pt inline preview still while the card scrolls. Fade the bottom or trailing edge only
when content extends past that edge. A tap on an image opens it alone. A tap elsewhere or Expand
opens the whole brief in a full-screen inspector with two-way scrolling and pinch zoom. Images and
videos open full screen too. Keep the same inspector when switching files in a set that includes
HTML, an image or a video. Other sets open in a padded large sheet.

Only Mac uses `minimumWidthPt` to size the attached card and inspector sheet. The sheet is as tall
as the visible screen less 48 pt. Done and Escape return to the same draft.
The expanded web document has its own interaction state. Visual comparisons retain their
comparison session.

Give controls visible keyboard focus, a VoiceOver name and a native target of at least
28 pt on Mac and 44 pt on iOS. Show hover and press feedback. Mark selection with a check
and tint. Keep disabled values legible. Explain what enables submission. Announce changes
in delivery state. Respect system motion preferences.

## Permanent references

Use the [synthetic inbox](fixtures/synthetic/decision-cards/README.md) for visual review.
The cover palette demo shows Coastal Light beside two alternatives. Raw 404 tests the
850-character summary, generated filename, embedded image and lowercase approval choices.
