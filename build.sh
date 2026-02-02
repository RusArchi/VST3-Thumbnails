#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
cd "$ROOT_DIR"

OUT="${OUT:-./vst_screens}"

SDK="${VST3_SDK_DIR:-./third_party/vst3sdk}"
ARCHS="${ARCHS:-arm64}"

if [[ ! -d "$SDK" ]]; then
  echo "Missing VST3 SDK at: $SDK" >&2
  echo "Fetch it first:" >&2
  echo "  ./scripts/bootstrap_vst3sdk.sh" >&2
  exit 1
fi

if ! command -v clang++ >/dev/null 2>&1; then
  echo "clang++ not found. Install Xcode Command Line Tools:" >&2
  echo "  xcode-select --install" >&2
  exit 1
fi

archFlags=()
for a in $ARCHS; do
  archFlags+=("-arch" "$a")
done

clang++ \
  -std=c++17 \
  -O2 \
  -fobjc-arc \
  -I"$SDK" \
  -I"$SDK/pluginterfaces" \
  -I"$SDK/public.sdk" \
  -I"$SDK/base" \
  "${archFlags[@]}" \
  src/vst_screens.mm \
  "$SDK/pluginterfaces/base/funknown.cpp" \
  "$SDK/pluginterfaces/base/coreiids.cpp" \
  "$SDK/public.sdk/source/vst/vstinitiids.cpp" \
  "$SDK/public.sdk/source/common/commoniids.cpp" \
  "$SDK/public.sdk/source/common/commonstringconvert.cpp" \
  "$SDK/public.sdk/source/common/threadchecker_mac.mm" \
  "$SDK/public.sdk/source/vst/utility/stringconvert.cpp" \
  "$SDK/public.sdk/source/vst/hosting/module.cpp" \
  "$SDK/public.sdk/source/vst/hosting/module_mac.mm" \
  "$SDK/public.sdk/source/vst/hosting/connectionproxy.cpp" \
  "$SDK/public.sdk/source/vst/hosting/plugprovider.cpp" \
  "$SDK/public.sdk/source/vst/hosting/pluginterfacesupport.cpp" \
  "$SDK/public.sdk/source/vst/hosting/hostclasses.cpp" \
  -framework Cocoa \
  -framework Foundation \
  -framework CoreFoundation \
  -framework CoreGraphics \
  -o "$OUT"

echo "Built: $OUT"
