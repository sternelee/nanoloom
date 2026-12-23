# nanoloom

<p align="center">
  <img src="docs/images/editor.png" alt="nanoloom's editor: the preview with its zoom, the inspector's background colors, and the timeline with a clip and a zoom" width="760">
</p>

A screen recorder and editor for macOS, built on [nanoui](https://github.com/justrach/nanoui) in Zig, in Codegraff's colors. It follows [Shitty Screen Studio](https://github.com/hewliyang/shitty-screen-studio) by [Li Yang](https://github.com/hewliyang), with his permission, by way of [Recorder](https://github.com/justrach/shitty-screen-studio).

Record a display or a window. nanoloom logs your cursor and clicks as you go, so the edit can zoom where you worked. Then trim, speed up, dress and export.

- **Capture:** a floating capture bar, as Screen Studio's. It records a whole display, a dragged region of it (with the region's border kept on screen while recording), or one window (pick from the list of open windows), with an optional webcam overlay recorded beside it. The region picker snaps to hovered windows and, when Accessibility access is granted, to controls inside them; a frozen-screenshot pixel detector also finds closed cards, images and long sidebar/dialog panels, including when Accessibility isn't granted. Click takes the highlighted candidate, the scroll wheel or arrow keys step out to enclosing areas, and dragging still draws a free region. ScreenCaptureKit records into HEVC, with the system's sound and the microphone (macOS 15) as AAC tracks. The system cursor is left out, because nanoloom draws its own. The bar stays out of the recording.
- **Webcam:** toggle Camera in the capture bar. The editor draws it as a picture-in-picture bubble, with corner position, size, mirroring, circular or rounded shape, and a separate camera file beside `screen.mp4` so it stays editable.
- **Library:** recordings live in `~/Movies/Shitty Screen Studio`, the same library the reference uses, in the same format (`screen.mp4` and `recording.json`). Recordings made with either app open in the other.
- **Timeline:** split at the playhead, remove clips, trim a clip by dragging its edges, and set a clip's speed from 0.5× to 4×. Undo and redo.
- **Zooms:** made automatically from your clicks, or added, resized and deleted by hand. The camera pushes in toward the click, follows the cursor with a dead zone, and eases out, as the reference's motion does.
- **Design:** a background of macOS wallpapers, gradients, colors or your own picture, with a blur. Then the canvas's aspect ratio, padding, roundness and shadow. Presets set the look in one click, and each slider resets.
- **Sound:** what was recorded plays along in the editor and goes into the export, cut and sped up with the timeline.
- **Motion:** the interface moves with nanoui's `ui.motion`. Takes come in one by one, menus spring open, tabs slide and zooms pop in.
- **Cursor:** spring-smoothed, in black, white or amber, at any size, with click ripples.
- **Export:** an H.264 MP4 at 1080p, drawn by the same view as the preview, so what you see is what you get.
- **Subtitles:** generate timed subtitle cues from the recording's edited audio with Apple's Speech Framework, edit their text, font, size and colors, see them live in the preview, optionally burn them into the exported video (`Merge into Video`), and save `export.srt` / `export.vtt`.
- **S3 upload:** configure an S3-compatible server (AWS S3, Cloudflare R2, MinIO) in S3 settings, then upload the finished export with one click. Requests use path-style addressing and AWS Signature Version 4.

Requires macOS 13 or later on Apple silicon.

## Download

[Download nanoloom](https://github.com/justrach/nanoloom/releases/latest/download/nanoloom-macos-arm64.dmg) (signed and notarized), open the disk image, and drag nanoloom to Applications. Each [release](https://github.com/justrach/nanoloom/releases) lists the image's SHA-256.

## Build

```sh
zig build run                     # against the pinned nanoui
zig build test --fork=../..       # inside a nanoui checkout, against it
VERSION=0.1.0 sh macos/package.sh # nanoloom.app and a disk image
```

Open the app bundle rather than the bare binary, so that Screen Recording permission belongs to nanoloom and not to your terminal. `nanoloom <recording folder>` opens a recording in the editor.

## How it's made

Every frame is a nanoui view (`src/canvas.zig`): the background, the screen with its corners and shadow, the zoom, the ripples and the cursor. In the editor it draws the preview. In export, nanoui renders it offscreen and the pixels go to the encoder. Video frames reach nanoui as textures: each CVPixelBuffer is wrapped for Metal without a copy (`ui.texture`).

AVFoundation, CoreMedia, CoreVideo and ScreenCaptureKit are called directly through nanoui's Objective-C runtime, with no headers and no shims.

The tests use videos they generate in temporary folders and never capture the screen. They cover the model, motion, decoding and encoding, the canvas, an edited export, and the editor through its views.

## Not yet

Compared with the reference, nanoloom doesn't yet have:

- the webcam and the event (self-recording) mode
- area capture
- the keystroke overlay
- motion blur
- the Codegraff edit assistant

## Credits

- **[Li Yang](https://github.com/hewliyang)** ([@hewliyang](https://github.com/hewliyang)) made [Shitty Screen Studio](https://github.com/hewliyang/shitty-screen-studio), and nanoloom follows it with his permission. That covers its camera motion (the push in, the dead zone, the ease out), auto-zooms from clicks, the stop-button trim, the style settings and the recording format. He's a contributor to this project. See [third-party notices](THIRD_PARTY_NOTICES.md).
- **[nanoui](https://github.com/justrach/nanoui)** draws everything, from the canvas to the motion.
- [Screen Studio](https://screen.studio) for the look of a capture bar and an editor that zooms where you clicked.
