# Contributing

Thanks for considering contributing!

## Development setup

- macOS (Apple Silicon recommended)
- Xcode Command Line Tools (`xcode-select --install`)
- VST3 SDK checked out to `third_party/vst3sdk` (see `scripts/bootstrap_vst3sdk.sh`)

Build:

```bash
./build.sh
```

## Reporting issues

When reporting a bug, please include:

- macOS version, CPU (arm64/x86_64)
- the command you ran (and output with `--verbose`)
- the plugin that failed (vendor/name/version, and whether it is arm64/x86_64)
- whether you saw any authorization/modal dialogs

## Pull requests

- Keep changes focused and minimal.
- Prefer improvements that make screenshotting more robust (timeouts, resizing, safer defaults).
- Avoid adding large binaries or generated screenshot folders to the repo.

