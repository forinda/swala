# Images, media and notebooks

## Images

An image file opens as its picture. swala reads PNG, JPEG, GIF, WebP, BMP, ICO, JPEG 2000 and SVG. It goes by what the file holds, not its name, so a PNG named `.txt` still shows as an image. SVG, BMP and ICO are the exceptions: they need their own extension.

It starts fitted to the tab. The status bar shows its size, zoom and format.

| Key | Does |
|---|---|
| Wheel | Zoom about the pointer |
| + and - | Zoom in and out |
| 0 | Fit to the tab |
| 1 | Show at 100% |
| Arrows, or a drag | Pan |

An SVG's Open as Text button (`image_toggle_text`) shows its source and goes back.

Good to know:
- Animations play, but only the first frame shows under reduced motion.
- A damaged image, or one over 256 MiB or 64 million pixels, shows as text or as the binary page.
- Ctrl+Plus, Ctrl+Minus and Ctrl+0 still zoom the font, not the image.

## Videos

A video file plays in its tab. swala plays WebM and Matroska (VP8, VP9), and MP4 and QuickTime (VP9). A video opens paused on its first picture and plays only when asked.

| Key | Does |
|---|---|
| Space or K, or a click | Play and pause |
| J and L | 10 seconds back and on |
| Left and Right | 5 seconds back and on |
| Home and End | Go to the start and the end |
| F | Fullscreen; Escape or F leaves |
| C | Captions on and off |

The bar along the bottom has the same controls and a seek bar.

**Captions:** a WebVTT or SubRip file beside the video with its name (`clip.vtt`, `clip.en.srt`) is offered in the bar's captions menu. Captions are off until chosen.

Good to know:
- There's no sound yet.
- H.264 and AV1 aren't decoded. Such a video, or one over 256 MiB, shows the binary page.
- A playing video pauses when you show another tab.
- A Matroska file's own subtitle tracks aren't offered.

## Audio

A WAV file plays in its tab, with play, a seek bar, mute and volume. Nothing plays until asked.

| Key | Does |
|---|---|
| Space or K | Play and pause |
| J and L | 10 seconds back and on |
| Left and Right | 5 seconds back and on |
| Home and End | Go to the start and the end |
| Up and Down | Change the volume |
| M | Mute |

Good to know:
- Sound needs the desktop's sound server (PulseAudio, or PipeWire through pipewire-pulse). Without one, Play is off.
- Files over 256 MiB, about six minutes of stereo, aren't played.
- Ogg, FLAC and MP3 aren't played yet.

## Notebooks

A Jupyter notebook (`.ipynb`, nbformat 4) opens as its cells. Code cells are editors colored in the notebook's language. Markdown cells are drawn as Markdown, and raw cells as text. Each code cell's outputs show under it.

Show JSON (`notebook_toggle_json`) shows the file's text instead. A file swala can't read as a notebook says why.

### Keys

The keys are VS Code's. Each one is a `notebook_*` command ([Commands](commands.md)).

In a cell:

| Key | Does |
|---|---|
| Escape | Leave the cell |
| Ctrl+Enter | Run it |
| Shift+Enter | Run it and go to the next |
| Ctrl+Z, Ctrl+Shift+Z | Undo and redo typing in the cell |

On the list of cells:

| Key | Does |
|---|---|
| Up and Down, or K and J | Select a cell |
| Enter | Edit it (a double click too, for Markdown) |
| A and B | Add a code cell above and below |
| D D | Delete it |
| M, Y, R | Make it Markdown, code or raw |
| Alt+Up and Alt+Down | Move it |
| Ctrl+Z | Undo the last change to the notebook |

### Saving and outputs

A notebook saves like any file. Only what you changed is written; the rest of the file is kept as it was.

Outputs are those the file holds. Streams show in their ANSI colors, errors as their traceback, and results as their image or text. A long output shows its first 5,000 lines.

Good to know:
- Running cells needs a kernel, which swala doesn't have yet.
- A code cell made Markdown or raw loses its outputs, as in Jupyter.
- HTML outputs show as their plain text.
