# ShotPolish

Menu bar screenshot tool for macOS 14+. Capture an area, window or screen, annotate it, redact sensitive parts, put it on a styled background and export or copy it.

## Features

- **Capture**: area or window (with loupe and edge snapping), full screen, scrolling area (stitched), optional delay (3/5/10/30 s).
- **Capture Text (OCR)**: on-device Vision OCR plus QR/barcode reading; text goes to the clipboard and the menu's *Copied Text* list.
- **Quick Save**: capture, style, save and copy in one step.
- **Editor**: arrow, line, rectangle, ellipse, pencil, marker, text, numbered steps, censor (solid/pixelate/blur), spotlight, measure, crop, color picker; undo/redo.
- **One-click redaction**: finds emails, phone numbers, IPv4 addresses, card numbers, US SSNs, API keys and faces.
- **Styling**: backgrounds, aspect presets (Auto, 1:1, 16:9, 4:3, 9:16), photo effects (Noir, Mono, Sepia, Chrome, Fade, Instant, Vivid, Process).
- **Output**: PNG, JPEG, HEIC, AVIF; copy, save to a chosen folder, or pin as a floating window.
- **History**: last 30 captures with editable annotations in `~/Library/Application Support/ShotPolish/History`.
- **Record Screen**: opens macOS' Screenshot toolbar.
- Open at Login toggle.

## Shortcuts

| Shortcut | Action |
| --- | --- |
| ⌃⌥S | Capture area or window |
| ⌃⌥F | Capture full screen |
| ⌃⌥T | Capture text (OCR) |
| ⌃⌥Q | Quick Save area |

Global hot keys use Carbon, so no Accessibility permission is needed.

## Build

Requires Xcode or the Command Line Tools (Swift 5.9+).

```bash
./build.sh                 # builds build/ShotPolish.app
open build/ShotPolish.app
```

On first capture macOS asks for **Screen Recording** permission (System Settings › Privacy & Security › Screen & System Audio Recording).

Ad-hoc signed builds lose that permission on every rebuild. Create a stable local signing identity once:

```bash
scripts/make-cert.sh
```

Without it, reset the grant after a rebuild:

```bash
tccutil reset ScreenCapture com.abinsabu.shotpolish
```

## Self-test

Checks OCR, redaction, annotations, filters, export, history and editor geometry on a synthetic screenshot. Needs no permissions and does not touch real history or settings.

```bash
build/ShotPolish.app/Contents/MacOS/ShotPolish --selftest
```

## Other

- Open an image directly: `open build/ShotPolish.app --args /path/to/image.png`
- Regenerate the app icon: `swift scripts/make-icon.swift`

## Project layout

| Path | Contents |
| --- | --- |
| `Sources/ShotPolish/AppDelegate.swift` | Menu bar item, hot keys, capture flow |
| `Sources/ShotPolish/Overlay.swift`, `Capture.swift` | Selection overlay, ScreenCaptureKit grab, geometry |
| `Sources/ShotPolish/Scroll.swift` | Scrolling capture and stitching |
| `Sources/ShotPolish/Editor.swift`, `Canvas.swift`, `Annotations.swift` | Editor window, tools, annotations |
| `Sources/ShotPolish/Redactor.swift` | Vision OCR, sensitive text, faces, codes |
| `Sources/ShotPolish/Renderer.swift`, `Filters.swift` | Background, aspect, effects |
| `Sources/ShotPolish/Output.swift` | Export, preferences, history, pin, toast |
| `Sources/ShotPolish/SelfTest.swift` | `--selftest` |
| `Resources/` | `Info.plist`, app icon |
| `scripts/` | Signing identity and icon generators |
