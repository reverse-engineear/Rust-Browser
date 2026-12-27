# Accessibility & ARIA semantics

This document describes the current accessibility layer of the Flutter browser
shell, the ARIA-like mapping used for Rust-engine scene boxes, the automated
audit tooling, and the limitations that remain (in particular on-device
TalkBack/VoiceOver testing and deeper DOM ARIA state emission from the Rust
engine).

## Current semantics layer

Rendered pages are painted by the Flutter `SceneCompositor` from scene boxes;
pointer/gesture overlays are visual only. Accessibility is exposed through
Flutter's `Semantics` widgets generated from the same scene boxes:

- **Page container** – `_CompositedPage` wraps the page in a semantics
  container labelled `Page content` with explicit child nodes.
- **Text** – each painted text box gets one `Semantics` node with its text
  (or optional `ariaLabel`), text direction (LTR/RTL/auto via
  `resolveBoxDirection`), `header`/`headingLevel` for headings, `link` +
  `linkUrl` + `onTap` for links, `button` for ARIA button roles, `enabled` for
  interactive boxes, `liveRegion` for live ARIA hints, and optional `hint` /
  `value`. The transparent long-press/link gesture overlays are wrapped in
  `ExcludeSemantics` so they never create duplicate unlabelled semantics nodes.
- **Form controls** – `_PageInput`, `_PageButton`, and `_PageSelect` emit
  native semantics for labels, values, disabled/enabled state, checkbox/radio
  checked state, `inMutuallyExclusiveGroup` for radios, `textField` /
  `obscured` / `multiline` / `readOnly` for text fields, file-input button
  semantics, and dropdown label/value semantics. Focused controls draw a
  visible 2px accent focus ring.
- **Images** – `_PageImage` emits `image: true` with the alt text (or
  `ariaLabel`). Empty-alt images are treated as decorative and excluded from
  semantics; the audit warns that alt text is missing because the scene cannot
  distinguish `alt=""` from a missing `alt` attribute.
- **Video placeholder** – `_VideoPlaceholder` exposes a button labelled
  `Play video <src>` with a hint about opening the built-in player.
- **Sticky/fixed layers** – sticky text boxes are exposed with the same
  semantics mapping as flow text; fixed boxes are rendered through the same
  `_PageView._boxLayers` path.
- **Announcements** – snackbar messages and the find-in-page match count use
  `Semantics(liveRegion: true, ...)` so screen readers announce them.

### ARIA-like role mapping (`app/lib/ui/a11y.dart`)

`a11yNodeForBox()` / `buildA11yNodes()` map a `SceneBox` to an `A11yNode`.
The Rust layout annotates each box from its owning DOM element (following text
nodes to their parent element and inline wrappers such as `<span>` to the
nearest semantic ancestor), so explicit HTML/ARIA metadata overrides the
heuristic fallback:

| Scene box | Inferred role | Notes |
| --- | --- | --- |
| `text` | `heading` / `link` / `text` | `href` → link; heading heuristic fallback: `fontSize >= 20` or bold `fontSize >= 17`; levels from `ariaLevel` (Rust emits `h1`-`h6`/`aria-level`) or typography |
| `button` | `button` | label from `ariaLabel`/`text`; disabled state from DOM/ARIA |
| `input` text/email/number/tel/url | `textField` | label from `ariaLabel` (including resolved `aria-labelledby`/associated `<label>`)/`text`/`placeholder`; placeholder is a hint when another label exists |
| `input` search / password / textarea | `searchBox` / `passwordField` / `textField` (multiline) | password values are never exposed in `value` |
| `input` checkbox / radio | `checkbox` / `radio` | `checked` state (native or `aria-checked`); radio is in a mutually exclusive group |
| `input` file / submit / button | `button` | opens the file picker or acts as a native button label |
| `select` | `comboBox` | label from `ariaLabel`/`text`/`placeholder`/associated `<label>`; value is the selected option label |
| `image` | `image` | label from `ariaLabel`/`alt`; empty label = decorative (audit warning) |
| `video` / `frame` / `canvas` | `video` / `frame` / `canvas` or `image` for named `canvas` | video placeholder is interactive |
| `block` / `svg` | `block` | decorative/structural unless given explicit ARIA label/role |

#### Rust scene metadata (`engine/src/scene.rs`, `engine/src/layout.rs`)

`BoxMeta` and scene JSON now carry optional accessibility fields (omitted when
default/empty to keep the scene small):

- `ariaRole` – effective role: explicit `role` attribute when present,
  otherwise a role inferred from the tag/type
- `ariaLabel` – explicit `aria-label` or text resolved from `aria-labelledby`
  idrefs, plus associated `<label>` text for form controls
- `ariaHidden` – effective `aria-hidden` state (including ancestor inheritance)
- `role` – explicit HTML `role` attribute
- `ariaLive` – `aria-live` (`polite`/`assertive`, inherited from ancestors)
- `ariaLevel` – `aria-level` or `h1`-`h6` level

Existing fields (`alt` for images, `placeholder`, `inputType`, `checked`,
`disabled`, `value`, `options`, `href`) continue to carry native semantics.
`aria-checked`/`aria-disabled` on checkbox/radio/button/select/input boxes are
reflected into the native `checked`/`disabled` fields.

Tag inference covers landmarks and structure (`nav`, `main`, `header`,
`footer`, `aside`, `section`, `article`, `form`, `dialog`), headings
(`h1`-`h6`), controls (`button`, `a[href]`, `input` types, `select`,
`textarea`, `summary`), images/media (`img`, `canvas`, `video`), lists
(`ul`/`ol`/`menu`/`li`), tables (`table`/`tr`/`td`/`th` including
`columnheader`/`rowheader`), and `label`/`details`. Explicit `role` values
always win over tag inference.

Recognised ARIA roles in Dart include `heading`, `link`, `button`, `menuitem`,
`tab`, `checkbox`, `switch`, `radio`, `textbox`, `searchbox`, `combobox`,
`listbox`, `spinbutton`, `slider`, `img`, `list`, `menu`, `listitem`, `option`,
`table`/`grid`, `row`, `columnheader`/`rowheader`, `cell`/`gridcell`, landmark
roles (`navigation`, `main`, `banner`, `contentinfo`, `complementary`,
`region`, `form`, `search`, `article`), `dialog`/`alertdialog`,
`presentation`/`none` (hidden from semantics and audit), and live roles
(`alert`, `status`, `log`, `marquee`, `timer`). Landmark nodes expose
`A11yNode.landmarkRole`.

## Keyboard, focus and motion

- Tab traversal uses `FocusTraversalGroup` with
  `ReadingOrderTraversalPolicy`; page controls are reachable in reading order.
- Visible 2px accent focus rings are drawn for page inputs, buttons and
  selects on pointer and keyboard focus.
- Keyboard shortcuts: `Ctrl/Cmd+F` find, `Ctrl/Cmd+D` bookmark, `Ctrl/Cmd+P`
  print to PDF, `Ctrl/Cmd+L` address bar, `Ctrl/Cmd+R`/F5 reload,
  `Ctrl/Cmd+T`/`W` tabs, `Ctrl/Cmd+`/`-`/`0` zoom, `Alt+←/→` history, `Esc`
  unfocus / clear highlight. Shortcuts are suppressed while a modal route is
  active so sheets/dialogs handle Escape/traversal themselves.
- **Reduced motion**: `_PageView` checks `MediaQuery.disableAnimations` (system
  "remove animations"/reduce motion). When enabled, CSS keyframe animations
  and transitions are skipped and the page renders its static scene directly
  (no animation ticker).
- **Text scaling**: Flutter shell chrome (top bar, menus, sheets, audit view)
  uses normal `MediaQuery` text scaling. The painted page scene keeps its
  layout-fixed font sizes from the Rust layout so text scaling cannot break the
  scene painter; users can use browser zoom (`Ctrl/Cmd +`/`-`/`0`) as the
  page-level scaling control. This limitation should be revisited if the
  renderer gains reflow-aware text scaling.

## Automated accessibility audit

### In-app summary

Open the browser menu → **Accessibility audit**, or **Settings →
Accessibility audit**. The sheet runs `analyzeSceneAccessibility()` on the
current scene and reports:

- headings, links (with/without text), buttons (with/without accessible name)
- form fields (with/without label), images (with/without alt)
- contrast warnings vs checked text colors, touch targets below 44×44
- duplicate control labels, duplicate DOM ids, focusable controls
- every issue with severity (`ERROR` / `WARNING` / `INFO`), code, message, box
  id and DOM id

### Command-line tool

From `app/`:

```bash
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  /tmp/opencode/flutter_src/bin/cache/dart-sdk/bin/dart run \
  --packages=/root/rust_browser/app/.dart_tool/package_config.json \
  tool/a11y_audit.dart
```

Pass local HTML file paths as arguments to audit them instead of the built-in
fixture:

```bash
WEBENGINE_LIB=/root/rust_browser/engine/target/release/libwebengine.so \
  dart run --packages=/root/rust_browser/app/.dart_tool/package_config.json \
  tool/a11y_audit.dart /path/to/page.html
```

The built-in fixture exercises headings, links, form controls (labels,
text/email inputs, textarea, submit button), an image with alt, Arabic RTL
text and Bengali text. The tool:

1. Loads each HTML fixture through `BrowserEngine.loadHtml()` (no network).
2. Runs the same pure `analyzeSceneAccessibility(scene)` analyzer used by the
   app sheet.
3. Prints per-fixture `PASS` / `WARN` / `FAIL` with counts, stat rows
   (including landmarks, dialogs, ARIA-labelled/hidden counts and invalid
   heading levels) and each issue, then an `A11Y SUMMARY`.
4. Also runs `auditHtmlAriaSource()` on the raw HTML to detect duplicate `id`
   attributes (`duplicate-aria-id`) and dangling `aria-labelledby` tokens
   (`aria-labelledby-missing-target`), merging those warnings into the report.
5. Exits non-zero when any **error** (critical) issue is present. With
   `A11Y_STRICT=1` warnings also cause a non-zero exit and `FAIL`.

### Checks implemented

- **Accessible names** – button must have a name (error); link must have text
  or `ariaLabel` (error); text/search/password/textarea/checkbox/radio form
  controls must have a label, associated `<label>`/resolved
  `aria-labelledby`, `ariaLabel`, or placeholder fallback (error). Selects
  without a label are warnings.
- **Label quality** – generic link text (`click here`, `here`, `read more`,
  `more`, `learn more`, …) and symbol-only labels are warnings.
- **Heading hierarchy** – first heading should be H1; level jumps greater than
  one are warnings; multiple H1s are informational; `ariaLevel` values outside
  1–6 are `invalid-heading-level` warnings.
- **Images** – missing alt/`ariaLabel` is a warning; explicitly `ariaHidden`
  images are skipped.
- **ARIA roles/landmarks/dialogs** – real `ariaRole`/`role` metadata is used for
  landmarks (`landmarkCount`, `landmarkRole`) and dialogs (`dialogCount`);
  dialogs without an accessible name are `missing-dialog-name` warnings.
- **Focus order & target size** – zero-size interactive boxes are errors;
  interactive controls smaller than 44×44 (configurable) are warnings;
  focusable order differing from visual top-to-bottom/left-to-right order is a
  warning.
- **Color contrast** – approximate WCAG 2.x contrast ratio between text color
  and effective background (own `bg`, last containing painted block before the
  box, or scene background); normal text threshold 4.5:1, large text
  (`fontSize >= 24` or bold `>= 18.66`) 3:1. Because gradients, opacity,
  overlays, pseudo-elements and images are approximated, failures are warnings.
- **Duplicates** – duplicate non-zero DOM ids among visible boxes are
  warnings (`duplicate-dom-id`); raw HTML fixtures also check duplicate `id`
  attributes (`duplicate-aria-id`); identical labels on multiple interactive
  controls are informational (and listed in the sheet).
- **ARIA hidden** – boxes with `ariaHidden` (including inherited ancestor
  state) or role `presentation`/`none` are excluded from semantics and audit
  checks; aria-hidden controls that remain focusable/interactive are reported as
  `aria-hidden-focusable` warnings.
- **ARIA references** – Rust resolves `aria-labelledby` idrefs into
  `ariaLabel`; unresolved references leave the control unnamed (caught by the
  missing-name/label checks) and raw HTML fixtures report
  `aria-labelledby-missing-target`.

## Tests

- `engine/src/layout.rs` (`cargo test --lib layout::tests`) covers the semantic
  HTML/ARIA annotation pass (`nav`, button `aria-label`, `h2`/`aria-level`,
  image `alt`, input `checked`/`disabled`, `dialog`, `aria-labelledby`
  resolution, `aria-hidden`, `aria-live`, explicit `role`) and scene JSON
  serialization.
- `test/a11y_audit_test.dart` covers the pure analyzer on synthetic scenes
  (headings, links, buttons, inputs, labels, images, contrast, touch targets,
  duplicates, ARIA overrides/hidden/landmarks/dialogs/invalid levels), JSON
  parsing of optional ARIA fields, source-level ARIA id checks, an FFI fixture
  audit, and the audit sheet widget.
- `test/home_screen_test.dart` covers the start/home screen.
- Run targeted tests from `app/`:

```bash
flutter test test/a11y_audit_test.dart test/home_screen_test.dart --no-pub
```

## Limitations

- **Not a full DOM accessibility tree.** Scene boxes are a flat display list,
  not the browser's accessibility tree; semantic grouping/table structure and
  landmarks are attached through the optional per-box ARIA fields on boxes that
  are actually emitted (for example a landmark container with no painted box
  attaches to its direct text box but may not appear if it only wraps child
  boxes with their own roles).
- **Limited ARIA state coverage.** Rust emits `ariaRole`/`role`, `ariaLabel`
  (including resolved `aria-labelledby` and associated labels), `ariaHidden`,
  `ariaLive`, `ariaLevel`, and reflects `aria-checked`/`aria-disabled` into
  existing form state. It does not yet expose `aria-describedby`,
  `aria-expanded`, `aria-selected`, `aria-controls`, `aria-current` or list/
  table hierarchy grouping. An unresolved `aria-labelledby` target is reported
  by the CLI source scan; in scene-only analysis it appears as an unnamed
  control via the normal missing-name/label checks.
- **Select labels** are promoted through `ariaLabel` when an explicit
  `aria-label`/`aria-labelledby` or associated `<label>` exists; unlabeled
  selects remain audit warnings rather than errors.
- **Empty native buttons on real pages.** Rust substitutes `Submit` for a
  visually empty `<button>` and icon-only buttons get a glyph such as `☰`
  when no ARIA label is present, so the audit cannot detect every unlabeled
  native button on real HTML pages; the pure analyzer still flags empty button
  labels in synthetic/enriched scenes.
- **Contrast is approximate.** It uses scene/box colors and a simple
  background approximation; CSS gradients, alpha compositing, `opacity`,
  filters, `background-image`, text-shadow and overlapping boxes are not
  fully modeled. Results are warnings, not WCAG conformance proof.
- **Touch target checks are heuristic** (44×44 threshold for controls) and do
  not account for spacing exceptions or platform metrics.
- **On-device TalkBack/VoiceOver audit is still pending.** Automated scene
  checks and Flutter `Semantics` unit/widget tests cannot verify actual screen
  reader speech, focus movement, gesture navigation, custom actions, or
  platform accessibility bridges on Android/iOS. A manual on-device pass
  (TalkBack on Android; VoiceOver on iOS/macOS) is required before marking the
  remaining accessibility task complete.
- To extend the native accessibility bridge beyond the current metadata:
  1. Add `ariaDescribedBy`, `ariaExpanded`, `ariaSelected`, `ariaControls`,
     `ariaCurrent` and table/list grouping metadata to
     `engine/src/scene.rs`/`layout.rs` box JSON.
  2. Extend `SceneBox` and `A11yNode` mapping for describedBy/expanded/
     selected/controls, then emit the corresponding `Semantics` flags/actions/
     roles in `home_page.dart`.
  3. Keep the Flutter accessibility tree connected (`WidgetsFlutterBinding`
     semantics are automatically bridged to Android `AccessibilityNodeInfo`
     and iOS `UIAccessibility` by Flutter); verify with TalkBack/VoiceOver on
     real devices, checking headings, forms, links, live updates, RTL, and
     focus order.
