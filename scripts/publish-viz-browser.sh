#!/usr/bin/env bash
# Package SpeedDial's patched out/Release Chromium + speeddial-viz-sidecar on
# the GCP builder VM, pull the portable Linux x86_64 .tar.zst archive locally,
# stop the GCP VM, and publish the archive + latest.json to Cloudflare R2
# (served from https://speeddial.sh/releases/viz-browser/linux-x64/).
#
# Usage:
#   scripts/publish-viz-browser.sh [version-suffix]   # e.g. sd1

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/.." && pwd)"
BUILDER="$SCRIPT_DIR/gcp-chromium-builder.sh"
SUFFIX="${1:-sd1}"
PLATFORM="linux-x64"
BUCKET="speeddial-releases"
ACCOUNT_ID="49be1a37d24df3d621647c105ea79bb0"
PREFIX="viz-browser/${PLATFORM}"
OUT_DIR="${REPO_ROOT}/.tmp-viz-release"
SSH_KEY="${GCP_SSH_KEY:-$HOME/.ssh/id_ed25519}"
KNOWN_HOSTS="$HOME/.config/speeddial/gcp-builder-known_hosts"

export PATH="$HOME/.local/bin:$HOME/.bun/bin:$PATH"

mkdir -p "$OUT_DIR"

echo "[publish-viz] Ensuring GCP builder VM is up..."
"$BUILDER" up

VM_IP="$(gcloud compute instances describe "${GCP_VM_NAME:-sd-chromium-builder}" \
  --project="${GCP_PROJECT:-oceanic-base-199721}" \
  --zone="${GCP_ZONE:-us-central1-a}" \
  --format='value(networkInterfaces[0].accessConfigs[0].natIP)')"
[[ -n "$VM_IP" ]] || { echo "Failed to resolve VM IP" >&2; exit 1; }

SSH_CMD="ssh -i $SSH_KEY -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$KNOWN_HOSTS -o ConnectTimeout=15"

echo "[publish-viz] Syncing packages/viz_sidecar to builder VM (${VM_IP})..."
rsync -az --delete --exclude target --exclude Cargo.lock -e "$SSH_CMD" \
  "$REPO_ROOT/packages/viz_sidecar/" "builder@${VM_IP}:/work/viz_sidecar/"

echo "[publish-viz] Building release speeddial-viz-sidecar and packaging bundle on VM..."
META_JSON="$("$BUILDER" ssh "
set -euo pipefail
cd /work/viz_sidecar
cargo build --release >&2

cd /work/chromium/src
CHROMIUM_VER=\$(awk -F= '/^MAJOR=/{ma=\$2} /^MINOR=/{mi=\$2} /^BUILD=/{b=\$2} /^PATCH=/{p=\$2} END{printf \"%s.%s.%s.%s\", ma, mi, b, p}' chrome/VERSION)
VERSION=\"\${CHROMIUM_VER}-${SUFFIX}\"
ARCHIVE=\"speeddial-viz-browser-\${VERSION}-${PLATFORM}.tar.zst\"
STAGE=\"/tmp/sd-viz-stage\"
rm -rf \"\$STAGE\" \"/tmp/\${ARCHIVE}\"
mkdir -p \"\$STAGE/locales\"

REL=\"/work/chromium/src/out/Release\"
cp -a \"\$REL/chrome\" \"\$STAGE/chrome\"
cp -a /work/viz_sidecar/target/release/speeddial-viz-sidecar \"\$STAGE/speeddial-viz-sidecar\"
for f in chrome_100_percent.pak chrome_200_percent.pak resources.pak icudtl.dat \
         v8_context_snapshot.bin snapshot_blob.bin chrome_crashpad_handler \
         libEGL.so libGLESv2.so libvk_swiftshader.so libvulkan.so.1 vk_swiftshader_icd.json; do
  if [[ -f \"\$REL/\$f\" ]]; then
    cp -a \"\$REL/\$f\" \"\$STAGE/\$f\"
  fi
done
cp -a \"\$REL/locales/en-US.pak\" \"\$STAGE/locales/en-US.pak\"
chmod +x \"\$STAGE/chrome\" \"\$STAGE/speeddial-viz-sidecar\"

tar -C \"\$STAGE\" -cf - . | zstd -T0 -12 -q -o \"/tmp/\${ARCHIVE}\"
SHA256=\$(sha256sum \"/tmp/\${ARCHIVE}\" | awk '{print \$1}')
SIZE=\$(stat -c%s \"/tmp/\${ARCHIVE}\")
printf '{\"version\":\"%s\",\"chromiumVersion\":\"%s\",\"platform\":\"%s\",\"archive\":\"%s\",\"sha256\":\"%s\",\"sizeBytes\":%s}\n' \
  \"\$VERSION\" \"\$CHROMIUM_VER\" \"${PLATFORM}\" \"\$ARCHIVE\" \"\$SHA256\" \"\$SIZE\"
")"

echo "[publish-viz] Built metadata: $META_JSON"
ARCHIVE="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["archive"])' "$META_JSON")"
VERSION="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["version"])' "$META_JSON")"
CHROMIUM_VER="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["chromiumVersion"])' "$META_JSON")"
SHA256="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["sha256"])' "$META_JSON")"
SIZE="$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["sizeBytes"])' "$META_JSON")"

echo "[publish-viz] Pulling /tmp/${ARCHIVE} (${SIZE} bytes)..."
rsync -az --info=progress2 -e "$SSH_CMD" "builder@${VM_IP}:/tmp/${ARCHIVE}" "${OUT_DIR}/${ARCHIVE}"

echo "[publish-viz] Stopping GCP builder VM immediately..."
"$BUILDER" down
"$BUILDER" status

LOCAL_SHA="$(sha256sum "${OUT_DIR}/${ARCHIVE}" | awk '{print $1}')"
if [[ "$LOCAL_SHA" != "$SHA256" ]]; then
  echo "[publish-viz] ERROR: local sha256 mismatch ($LOCAL_SHA != $SHA256)" >&2
  exit 1
fi

MANIFEST_FILE="${OUT_DIR}/latest.json"
python3 - "$VERSION" "$CHROMIUM_VER" "$PLATFORM" "$ARCHIVE" "$SHA256" "$SIZE" > "$MANIFEST_FILE" << 'PY'
import json, sys
version, chrom_ver, platform, archive, sha256, size = sys.argv[1:7]
print(json.dumps({
    "version": version,
    "chromiumVersion": chrom_ver,
    "platform": platform,
    "url": f"https://speeddial.sh/releases/viz-browser/{platform}/{archive}",
    "sha256": sha256,
    "sizeBytes": int(size),
}, indent=2))
PY

echo "[publish-viz] Uploading ${ARCHIVE} and latest.json to R2 (${BUCKET})..."
CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" wrangler r2 object put \
  "${BUCKET}/${PREFIX}/${ARCHIVE}" \
  --file "${OUT_DIR}/${ARCHIVE}" \
  --content-type "application/zstd" \
  --remote

CLOUDFLARE_ACCOUNT_ID="$ACCOUNT_ID" wrangler r2 object put \
  "${BUCKET}/${PREFIX}/latest.json" \
  --file "$MANIFEST_FILE" \
  --content-type "application/json; charset=utf-8" \
  --remote

echo "[publish-viz] Verifying live speeddial.sh URLs..."
curl -fsS "https://speeddial.sh/releases/${PREFIX}/latest.json"
echo
curl -fsSI "https://speeddial.sh/releases/${PREFIX}/${ARCHIVE}" | head -n 10
echo "[publish-viz] Done! Published ${VERSION}."
