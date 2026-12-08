#!/bin/zsh
# Download the MobileCLIP-S0 image encoder that names the gaze target (ObjectNamer.swift) into
# NabiApp/MobileCLIPImage.mlpackage. It is Apple's model, published under the Apple Sample Code
# License at huggingface.co/apple/coreml-mobileclip, so it is downloaded rather than kept in
# this repository. Without it the app still runs and uses YOLO's names.
#
#   ./get-mobileclip.sh
#
# Run `xcodegen generate` afterwards so the project picks it up (run-on-iphone.sh does both).
# The files are pinned to one revision and checked against their SHA-1 sums.
set -euo pipefail
cd "$(dirname "$0")"

REV=3e0a7bfb9fe83da8a3efaa3fd8f7df24214bb947
BASE="https://huggingface.co/apple/coreml-mobileclip/resolve/$REV/mobileclip_s0_image.mlpackage"
DEST=NabiApp/MobileCLIPImage.mlpackage

files=(
  "Manifest.json bf71a166eb102f184f30d0ad2e7e63a6304a7c1c"
  "Data/com.apple.CoreML/model.mlmodel 35659f080e7239d25f54b2c8a2cf2b2c3a304bf9"
  "Data/com.apple.CoreML/weights/weight.bin 87b6a1d956e3daede5b54a025a7fc339a3fc55dc"
)

check() {
  for entry in "${files[@]}"; do
    local f=${entry% *} sum=${entry#* }
    [[ -f "$1/$f" ]] && [[ "$(shasum "$1/$f" | cut -d' ' -f1)" == "$sum" ]] || return 1
  done
}

if check "$DEST"; then
  echo "MobileCLIP is already in $DEST."
  exit 0
fi

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
echo "Downloading MobileCLIP-S0 (about 23 MB) from Hugging Face..."
for entry in "${files[@]}"; do
  f=${entry% *}
  mkdir -p "$tmp/$(dirname "$f")"
  curl -fL --retry 3 -s -o "$tmp/$f" "$BASE/$f"
done
check "$tmp" || { echo "Downloaded files don't match the expected checksums."; exit 1; }
mkdir -p "$(dirname "$DEST")"
rm -rf "$DEST"
mv "$tmp" "$DEST"
trap - EXIT
echo "Saved $DEST."
