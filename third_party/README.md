# Third-party dependencies

This repo uses the **Steinberg VST3 SDK** for plugin discovery/hosting APIs.

To keep this repository lightweight, the SDK is **not committed** by default (it is ignored in
`.gitignore`). Fetch it locally via:

```bash
bash ./scripts/bootstrap_vst3sdk.sh
```

The SDK is licensed under the MIT License. See `THIRD_PARTY_NOTICES.md`.

