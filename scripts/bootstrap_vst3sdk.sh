#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

SDK_DIR="${VST3_SDK_DIR:-third_party/vst3sdk}"
SDK_GIT_URL="${VST3_SDK_GIT_URL:-https://github.com/steinbergmedia/vst3sdk.git}"
# Pinned to a known-good commit for this project.
SDK_GIT_REF="${VST3_SDK_GIT_REF:-58f8da7936800732561402d7936584ca4505de07}"

mkdir -p "$(dirname "$SDK_DIR")"

if [[ ! -d "$SDK_DIR/.git" ]]; then
  echo "Cloning VST3 SDK into: $SDK_DIR"
  git clone --recurse-submodules "$SDK_GIT_URL" "$SDK_DIR"
else
  echo "Using existing VST3 SDK checkout: $SDK_DIR"
fi

git -C "$SDK_DIR" fetch --tags --force
git -C "$SDK_DIR" checkout --force "$SDK_GIT_REF"
git -C "$SDK_DIR" submodule update --init --recursive

echo "VST3 SDK ready: $SDK_DIR"

