# VST3 Thumbnails for Reason & Cubase (macOS)

Generate thumbnail images for **all your installed VST3 plugins** so they show up nicely in:

- **Reason 12** (Plugin Screenshots)
- **Cubase Pro 15** (VST Thumbnails)

This tool opens each plugin UI in a small window, waits a moment, takes a screenshot, and moves on
to the next plugin.

The binary is called `vst_screens`.

Maintenance note: this was a “solve the thing” project for my own use. There are no guarantees or
plans for ongoing maintenance or new features — but you’re welcome to fork it, modify it, and reuse
it under the MIT license.

## Quick start (recommended)

1. Download the `vst_screens` binary (from Releases) or build it (see “Build from source” below).
   Tip: put it into an empty folder (e.g. on your Desktop) so the output is easy to find.
2. One-time: allow **Screen Recording** for your terminal app (or the `vst_screens` binary).  
   On macOS: System Settings → Privacy & Security → Screen Recording.
3. Run:

```bash
./vst_screens shoot --verbose --skip-existing --timeout 180 --delay 2.0
```

This will create two folders next to the binary:

- `./reason` (Reason-compatible thumbnails)
- `./cubase` (Cubase-compatible thumbnails)

## Install into the DAWs (copy the files)

By default, this tool writes to `./reason` and `./cubase` (relative to your current directory).

Copy/sync the output to:

- **Cubase Pro 15:** `~/Documents/Steinberg/VST Thumbnails`
- **Reason 12:** `~/Library/Application Support/Propellerhead Software/Reason/Plugin Screenshots`

Example (safe to re-run):

```bash
mkdir -p "$HOME/Documents/Steinberg/VST Thumbnails"
mkdir -p "$HOME/Library/Application Support/Propellerhead Software/Reason/Plugin Screenshots"

rsync -a --delete ./cubase/ "$HOME/Documents/Steinberg/VST Thumbnails/"
rsync -a --delete ./reason/ "$HOME/Library/Application Support/Propellerhead Software/Reason/Plugin Screenshots/"
```

Tip: quit Reason/Cubase while copying so they re-scan thumbnails cleanly.

## Common use-cases

Screenshot everything (effects + instruments):

```bash
./vst_screens shoot --verbose --skip-existing
```

Test one plugin by name:

```bash
./vst_screens shoot --match "Battery 4" --limit 1 --verbose
```

If some plugins render blank/cut, try a longer delay:

```bash
./vst_screens shoot --delay 3.0 --verbose --skip-existing
```

If the run gets stuck on a plugin, increase the watchdog timeout:

```bash
./vst_screens shoot --timeout 300 --verbose --skip-existing
```

## What it does

- Scans installed VST3 bundles (macOS default locations)
- Reads plugin metadata from the VST3 factory (CID / class name)
- Opens the plugin editor in a minimal host window, waits, screenshots, closes
- Writes files in formats expected by Reason 12 and Steinberg Cubase:
  - **Reason**:
    - `reason/vst3.<CID>.<Name>_browser.png`
    - `reason/vst3.<CID>.<Name>_device.png`
  - **Cubase**:
    - `cubase/<CID>.png`

`<CID>` is the VST3 UID (32 uppercase hex chars) of the audio module class.

Default scan locations on macOS are typically:

- `/Library/Audio/Plug-Ins/VST3`
- `~/Library/Audio/Plug-Ins/VST3`

## Supported platforms

- **Tested:** macOS **Tahoe** on **M1 Max (arm64)**.
- **Likely (untested):** other Apple Silicon Macs.
- **Not tested:** Intel macOS / other OSes. It might work, but it is unverified.

The tool automatically runs plugins via `/usr/bin/arch` (native arm64 when available, or x86_64
under Rosetta when the plugin is Intel-only).

## Build from source (advanced)

Prereqs:

- Xcode Command Line Tools: `xcode-select --install`
- Steinberg VST3 SDK (fetched locally into `third_party/vst3sdk`)

Fetch the SDK:

```bash
bash ./scripts/bootstrap_vst3sdk.sh
```

Build:

```bash
bash ./build.sh
```

This produces `./vst_screens`.

## CLI reference

```
vst_screens list
  [--match <text>] [--module <path>] [--limit <n>]

vst_screens shoot
  [--match <text>] [--module <path>] [--limit <n>]
  [--delay <sec>] [--timeout <sec>] [--skip-existing]
  [--size <WxH>] [--reason-browser-size <WxH>] [--reason-device-size <WxH>]
  [--cubase-size <WxH>] [--verbose]
```

Notes:

- `--match` is a case-insensitive substring match against the VST3 class name.
- `--module` can be specified multiple times; if omitted, the tool scans macOS defaults.
- `--delay` defaults to `2.0` seconds.
- `--timeout` defaults to `120` seconds per plugin (watchdog kill + continue).
- `--skip-existing` skips plugins where all three expected output files already exist.

## Output sizes

- **Reason 12** thumbnails must be *exact sizes*, otherwise the UI thumbnail layout breaks:
  - browser: `130x85`
  - device: `158x104`
- **Cubase** output is saved in the plugin editor’s native size by default.

You *can* override sizes, but changing Reason sizes is not recommended:

```bash
./vst_screens shoot --match "Battery 4" --limit 1 \
  --reason-browser-size 130x85 \
  --reason-device-size 158x104
```

For Cubase, you can force scaling:

```bash
./vst_screens shoot --match "Battery 4" --limit 1 --cubase-size 1024x768
```

## Caveats / troubleshooting

- This is not truly “headless”: plugin GUIs are created in a Cocoa window. You probably don’t want
  to use your computer while it runs.
- Some plugins show activation dialogs / modal windows or depend on a “real” host — those may fail.
- If screenshots are blank/black on your macOS version, you may need to grant **Screen Recording**
  permission to the terminal app (or the built binary), then re-run.
- If screenshots look cut/unfinished, increase `--delay` (some plugins need more time to draw).

## License

MIT — see `LICENSE`. See `THIRD_PARTY_NOTICES.md` for VST3 SDK attribution.
