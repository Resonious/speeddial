#!/usr/bin/env bash
# On-demand GCP Spot Chromium builder with hard idle-cost guardrails.
#
# Guardrails:
#   1. Spot VM (c2d-highcpu-56: 56 vCPU / 112 GB RAM) with STOP on preemption.
#   2. GCP-enforced --max-run-duration (default 2h) -> forced STOP even if hung.
#   3. On-VM systemd idle watchdog -> powers off after IDLE_MINUTES (default 20)
#      with no SSH sessions or active build/fetch processes.
#   4. Persistent 250 GB pd-balanced data disk (/work) survives stop/preemption.
#
# Usage:
#   scripts/gcp-chromium-builder.sh status
#   scripts/gcp-chromium-builder.sh up
#   scripts/gcp-chromium-builder.sh down
#   scripts/gcp-chromium-builder.sh destroy [--delete-disk]
#   scripts/gcp-chromium-builder.sh ssh [remote command...]
#   scripts/gcp-chromium-builder.sh bootstrap
#   scripts/gcp-chromium-builder.sh fetch
#   scripts/gcp-chromium-builder.sh build [target]   # default: chrome
#   scripts/gcp-chromium-builder.sh pull <remote-path-under-/work> [local-dest]

set -euo pipefail

PROJECT="${GCP_PROJECT:-oceanic-base-199721}"
ZONE="${GCP_ZONE:-us-central1-a}"
VM_NAME="${GCP_VM_NAME:-sd-chromium-builder}"
DISK_NAME="${GCP_DISK_NAME:-sd-chromium-work}"
DISK_SIZE_GB="${GCP_DISK_SIZE_GB:-250}"
DISK_TYPE="${GCP_DISK_TYPE:-pd-balanced}"
MACHINE_TYPE="${GCP_MACHINE_TYPE:-c2d-highcpu-56}"
PROVISIONING_MODEL="${GCP_PROVISIONING_MODEL:-SPOT}"
MAX_RUN_DURATION="${GCP_MAX_RUN_DURATION:-7200s}"
IDLE_MINUTES="${GCP_IDLE_MINUTES:-20}"
SSH_USER="${GCP_SSH_USER:-builder}"
SSH_KEY="${GCP_SSH_KEY:-$HOME/.ssh/id_ed25519}"
SSH_PUB_KEY="${GCP_SSH_PUB_KEY:-${SSH_KEY}.pub}"
SA_KEY_FILE="${GCP_SA_KEY_FILE:-$HOME/.config/speeddial/gcp-chromium-builder.json}"
IMAGE_FAMILY="${GCP_IMAGE_FAMILY:-ubuntu-2404-lts-amd64}"
IMAGE_PROJECT="${GCP_IMAGE_PROJECT:-ubuntu-os-cloud}"

export PATH="$HOME/.local/bin:$PATH"

log() {
  printf '[gcp-builder] %s\n' "$*" >&2
}

die() {
  printf '[gcp-builder] ERROR: %s\n' "$*" >&2
  exit 1
}

ensure_auth() {
  command -v gcloud >/dev/null 2>&1 || die "gcloud not found on PATH"
  if [[ -f "$SA_KEY_FILE" ]]; then
    local active
    active="$(gcloud auth list --filter=status:ACTIVE --format='value(account)' 2>/dev/null || true)"
    if [[ -z "$active" ]]; then
      gcloud auth activate-service-account --key-file="$SA_KEY_FILE" --quiet >/dev/null
    fi
  fi
}

vm_status() {
  gcloud compute instances describe "$VM_NAME" \
    --project="$PROJECT" --zone="$ZONE" \
    --format='value(status)' 2>/dev/null || true
}

vm_ip() {
  gcloud compute instances describe "$VM_NAME" \
    --project="$PROJECT" --zone="$ZONE" \
    --format='value(networkInterfaces[0].accessConfigs[0].natIP)' 2>/dev/null || true
}

disk_exists() {
  gcloud compute disks describe "$DISK_NAME" \
    --project="$PROJECT" --zone="$ZONE" \
    --format='value(name)' >/dev/null 2>&1
}

ssh_opts() {
  printf '%s\n' \
    -i "$SSH_KEY" \
    -o StrictHostKeyChecking=accept-new \
    -o UserKnownHostsFile="$HOME/.config/speeddial/gcp-builder-known_hosts" \
    -o ConnectTimeout=10 \
    -o ServerAliveInterval=30 \
    -o ServerAliveCountMax=4
}

build_startup_script() {
  cat <<STARTUP_EOF
#!/usr/bin/env bash
set -euo pipefail
exec > >(tee -a /var/log/sd-builder-init.log) 2>&1

SSH_USER="${SSH_USER}"
IDLE_MINUTES="${IDLE_MINUTES}"
WORK_DEV="/dev/disk/by-id/google-work"
WORK_DIR="/work"

echo "=== sd-chromium-builder boot \$(date -Is) ==="

if ! id -u "\$SSH_USER" >/dev/null 2>&1; then
  useradd -m -s /bin/bash -G sudo "\$SSH_USER"
  echo "\$SSH_USER ALL=(ALL) NOPASSWD:ALL" > "/etc/sudoers.d/90-\$SSH_USER"
  chmod 0440 "/etc/sudoers.d/90-\$SSH_USER"
fi

# Format persistent work disk once and mount at /work.
mkdir -p "\$WORK_DIR"
if [[ -b "\$WORK_DEV" ]]; then
  if ! blkid "\$WORK_DEV" >/dev/null 2>&1; then
    echo "Formatting \$WORK_DEV as ext4..."
    mkfs.ext4 -F -m 1 "\$WORK_DEV"
  fi
  if ! mountpoint -q "\$WORK_DIR"; then
    mount -o discard,defaults,noatime "\$WORK_DEV" "\$WORK_DIR"
  fi
  if ! grep -q "\$WORK_DEV" /etc/fstab; then
    echo "\$WORK_DEV \$WORK_DIR ext4 discard,defaults,noatime,nofail 0 2" >> /etc/fstab
  fi
  chown "\$SSH_USER:\$SSH_USER" "\$WORK_DIR"
fi

# Install systemd idle-shutdown watchdog (runs every 2 minutes).
cat <<'WATCHDOG' > /usr/local/bin/sd-idle-watchdog.sh
#!/usr/bin/env bash
set -euo pipefail

IDLE_MINUTES="\${1:-20}"
STATE_FILE="/run/sd-idle-since"
BOOT_GRACE_SECS=300

uptime_secs="\$(awk '{print int(\$1)}' /proc/uptime)"
if (( uptime_secs < BOOT_GRACE_SECS )); then
  rm -f "\$STATE_FILE"
  exit 0
fi

busy=0
# Active interactive SSH sessions or established TCP port 22 connections.
if ss -Htn state established '( sport = :22 )' 2>/dev/null | grep -q .; then
  busy=1
fi
# Active Chromium checkout / build / transfer processes.
if pgrep -x 'ninja|autoninja|siso|clang|clang\+\+|lld|ld\.lld|gclient|fetch|git|rsync|tar|zstd|python3|curl' >/dev/null 2>&1; then
  # Ignore our own python/system daemons owned by root; check builder user.
  if pgrep -u "${SSH_USER}" -f 'ninja|siso|clang|lld|gclient|fetch|git|rsync|tar|install-build-deps|bootstrap' >/dev/null 2>&1; then
    busy=1
  fi
fi
# Manual keep-alive override file.
if [[ -f /tmp/sd-keep-alive ]]; then
  busy=1
fi

now="\$(date +%s)"
if (( busy == 1 )); then
  rm -f "\$STATE_FILE"
  exit 0
fi

if [[ ! -f "\$STATE_FILE" ]]; then
  echo "\$now" > "\$STATE_FILE"
  exit 0
fi

idle_since="\$(cat "\$STATE_FILE" 2>/dev/null || echo "\$now")"
idle_secs="\$(( now - idle_since ))"
if (( idle_secs >= IDLE_MINUTES * 60 )); then
  logger -t sd-idle-watchdog "Idle for \${idle_secs}s (>= \${IDLE_MINUTES}m); powering off VM."
  systemctl poweroff
fi
WATCHDOG
chmod 0755 /usr/local/bin/sd-idle-watchdog.sh

cat <<UNIT > /etc/systemd/system/sd-idle-watchdog.service
[Unit]
Description=SpeedDial Chromium Builder Idle Watchdog

[Service]
Type=oneshot
ExecStart=/usr/local/bin/sd-idle-watchdog.sh \${IDLE_MINUTES}
UNIT

cat <<TIMER > /etc/systemd/system/sd-idle-watchdog.timer
[Unit]
Description=Run SpeedDial idle watchdog every 2 minutes

[Timer]
OnBootSec=3min
OnUnitActiveSec=2min
AccuracySec=15s

[Install]
WantedBy=timers.target
TIMER

systemctl daemon-reload
systemctl enable --now sd-idle-watchdog.timer
touch /run/sd-builder-ready
echo "=== sd-chromium-builder ready \$(date -Is) ==="
STARTUP_EOF
}

cmd_status() {
  ensure_auth
  local st ip disk_st
  st="$(vm_status)"
  if [[ -z "$st" ]]; then
    echo "VM:   $VM_NAME ($ZONE) -> NOT CREATED"
  else
    ip="$(vm_ip)"
    echo "VM:   $VM_NAME ($ZONE) -> $st (ip=${ip:-none}, type=$MACHINE_TYPE, model=$PROVISIONING_MODEL)"
  fi
  if disk_exists; then
    disk_st="$(gcloud compute disks describe "$DISK_NAME" --project="$PROJECT" --zone="$ZONE" --format='value(sizeGb,type.basename(),status)')"
    echo "Disk: $DISK_NAME ($ZONE) -> $disk_st"
  else
    echo "Disk: $DISK_NAME ($ZONE) -> NOT CREATED"
  fi
}

cmd_up() {
  ensure_auth
  [[ -f "$SSH_PUB_KEY" ]] || die "SSH public key not found at $SSH_PUB_KEY"
  mkdir -m 700 -p "$HOME/.config/speeddial"

  if ! disk_exists; then
    log "Creating persistent data disk $DISK_NAME (${DISK_SIZE_GB} GB $DISK_TYPE) in $ZONE..."
    gcloud compute disks create "$DISK_NAME" \
      --project="$PROJECT" \
      --zone="$ZONE" \
      --size="${DISK_SIZE_GB}GB" \
      --type="$DISK_TYPE" \
      --quiet
  fi

  local st
  st="$(vm_status)"
  if [[ -z "$st" ]]; then
    local pubkey startup_file ssh_meta_file
    pubkey="$(cat "$SSH_PUB_KEY")"
    startup_file="$(mktemp)"
    ssh_meta_file="$(mktemp)"
    trap 'rm -f "$startup_file" "$ssh_meta_file"' RETURN
    build_startup_script > "$startup_file"
    printf '%s:%s\n' "$SSH_USER" "$pubkey" > "$ssh_meta_file"

    local -a create_args=(
      compute instances create "$VM_NAME"
      --project="$PROJECT"
      --zone="$ZONE"
      --machine-type="$MACHINE_TYPE"
      --image-family="$IMAGE_FAMILY"
      --image-project="$IMAGE_PROJECT"
      --boot-disk-size=20GB
      --boot-disk-type=pd-balanced
      --disk="name=$DISK_NAME,device-name=work,mode=rw,boot=no,auto-delete=no"
      --metadata-from-file="startup-script=$startup_file,ssh-keys=$ssh_meta_file"
      --metadata="block-project-ssh-keys=TRUE"
      --max-run-duration="$MAX_RUN_DURATION"
      --instance-termination-action=STOP
      --no-service-account
      --no-scopes
      --quiet
    )
    if [[ "$PROVISIONING_MODEL" == "SPOT" ]]; then
      create_args+=(--provisioning-model=SPOT)
    fi

    log "Creating $PROVISIONING_MODEL VM $VM_NAME ($MACHINE_TYPE, max-run=$MAX_RUN_DURATION) in $ZONE..."
    gcloud "${create_args[@]}"
  elif [[ "$st" != "RUNNING" ]]; then
    log "Starting stopped VM $VM_NAME in $ZONE..."
    gcloud compute instances start "$VM_NAME" \
      --project="$PROJECT" --zone="$ZONE" --quiet
  else
    log "VM $VM_NAME is already RUNNING."
  fi

  local ip=""
  for _ in $(seq 1 30); do
    ip="$(vm_ip)"
    [[ -n "$ip" ]] && break
    sleep 2
  done
  [[ -n "$ip" ]] || die "VM started but no external IP assigned"

  log "Waiting for SSH and /work mount on $SSH_USER@$ip..."
  local -a opts
  mapfile -t opts < <(ssh_opts)
  for _ in $(seq 1 45); do
    if ssh "${opts[@]}" -o BatchMode=yes "$SSH_USER@$ip" \
      'test -f /run/sd-builder-ready && mountpoint -q /work' >/dev/null 2>&1; then
      log "Ready! $SSH_USER@$ip (idle auto-shutdown: ${IDLE_MINUTES}m, hard GCP cap: $MAX_RUN_DURATION)"
      return 0
    fi
    sleep 3
  done
  die "Timed out waiting for VM readiness on $SSH_USER@$ip (check /var/log/sd-builder-init.log)"
}

cmd_down() {
  ensure_auth
  local st
  st="$(vm_status)"
  if [[ -z "$st" ]]; then
    log "VM $VM_NAME does not exist."
    return 0
  fi
  if [[ "$st" == "TERMINATED" || "$st" == "STOPPED" ]]; then
    log "VM $VM_NAME is already stopped ($st)."
    return 0
  fi
  log "Stopping VM $VM_NAME ($ZONE)..."
  gcloud compute instances stop "$VM_NAME" \
    --project="$PROJECT" --zone="$ZONE" --quiet
  log "Stopped. Compute cost is now \$0/hr; persistent disk $DISK_NAME preserved."
}

cmd_destroy() {
  ensure_auth
  local delete_disk=0
  if [[ "${1:-}" == "--delete-disk" ]]; then
    delete_disk=1
  fi
  if [[ -n "$(vm_status)" ]]; then
    log "Deleting VM $VM_NAME ($ZONE)..."
    gcloud compute instances delete "$VM_NAME" \
      --project="$PROJECT" --zone="$ZONE" --quiet
  else
    log "VM $VM_NAME already absent."
  fi
  if (( delete_disk == 1 )); then
    if disk_exists; then
      log "Deleting persistent disk $DISK_NAME ($ZONE)..."
      gcloud compute disks delete "$DISK_NAME" \
        --project="$PROJECT" --zone="$ZONE" --quiet
    fi
  else
    log "Kept persistent disk $DISK_NAME (pass --delete-disk to delete it too)."
  fi
}

cmd_ssh() {
  ensure_auth
  local ip
  ip="$(vm_ip)"
  [[ -n "$ip" ]] || die "VM $VM_NAME is not running (run: $0 up)"
  local -a opts
  mapfile -t opts < <(ssh_opts)
  exec ssh "${opts[@]}" "$SSH_USER@$ip" "$@"
}

cmd_bootstrap() {
  ensure_auth
  local ip
  ip="$(vm_ip)"
  [[ -n "$ip" ]] || die "VM $VM_NAME is not running (run: $0 up)"
  local -a opts
  mapfile -t opts < <(ssh_opts)
  log "Bootstrapping Chromium build prerequisites + depot_tools on $ip..."
  ssh "${opts[@]}" "$SSH_USER@$ip" 'bash -s' <<'REMOTE'
set -euo pipefail
sudo apt-get update -qq
sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq \
  git curl python3 python3-pip pkg-config lsb-release sudo rsync zstd jq unzip xz-utils \
  build-essential ninja-build ccache

mkdir -p /work
if [[ ! -d /work/depot_tools ]]; then
  git clone --depth=1 https://chromium.googlesource.com/chromium/tools/depot_tools.git /work/depot_tools
else
  git -C /work/depot_tools pull --ff-only || true
fi

if ! grep -q '/work/depot_tools' "$HOME/.bashrc"; then
  echo 'export PATH="/work/depot_tools:$PATH"' >> "$HOME/.bashrc"
fi
export PATH="/work/depot_tools:$PATH"
git config --global core.autocrlf false
git config --global core.filemode false
git config --global branch.autosetuprebase always
echo "Bootstrap complete: $(nproc) vCPUs, $(free -h | awk '/Mem:/ {print $2}') RAM, $(df -h /work | awk 'NR==2 {print $4}') free on /work"
REMOTE
}

cmd_fetch() {
  ensure_auth
  local ip
  ip="$(vm_ip)"
  [[ -n "$ip" ]] || die "VM $VM_NAME is not running (run: $0 up)"
  local -a opts
  mapfile -t opts < <(ssh_opts)
  log "Fetching shallow Chromium source into /work/chromium (first run takes ~10-15 min)..."
  ssh "${opts[@]}" "$SSH_USER@$ip" 'bash -s' <<'REMOTE'
set -euo pipefail
export PATH="/work/depot_tools:$PATH"
mkdir -p /work/chromium
cd /work/chromium
if [[ ! -d /work/chromium/src ]]; then
  fetch --nohooks --no-history chromium
fi
cd /work/chromium/src
INSTALL_HELP="$(./build/install-build-deps.sh --help 2>&1 || true)"
INSTALL_FLAGS=(--no-prompt)
for flag in --no-arm --no-chromeos-fonts --no-nacl --no-backwards-compatible; do
  if grep -q -- "$flag" <<<"$INSTALL_HELP"; then
    INSTALL_FLAGS+=("$flag")
  fi
done
sudo ./build/install-build-deps.sh "${INSTALL_FLAGS[@]}"
gclient runhooks

mkdir -p out/Default
if [[ ! -f out/Default/args.gn ]]; then
  cat <<'GN' > out/Default/args.gn
is_debug = false
is_component_build = true
symbol_level = 0
blink_symbol_level = 0
v8_symbol_level = 0
use_thin_lto = false
proprietary_codecs = true
ffmpeg_branding = "Chrome"
GN
fi
gn gen out/Default
echo "Chromium checkout & GN generation complete!"
REMOTE
}

cmd_build() {
  ensure_auth
  local target="${1:-chrome}"
  local ip
  ip="$(vm_ip)"
  [[ -n "$ip" ]] || die "VM $VM_NAME is not running (run: $0 up)"
  local -a opts
  mapfile -t opts < <(ssh_opts)
  log "Building target '$target' on $ip..."
  ssh "${opts[@]}" "$SSH_USER@$ip" "export PATH=/work/depot_tools:\$PATH && cd /work/chromium/src && autoninja -C out/Default $(printf '%q' "$target")"
}

cmd_pull() {
  ensure_auth
  local remote="${1:?Usage: $0 pull <path-under-/work> [local-dest]}"
  local dest="${2:-.}"
  local ip
  ip="$(vm_ip)"
  [[ -n "$ip" ]] || die "VM $VM_NAME is not running (run: $0 up)"
  local ssh_cmd="ssh -i $SSH_KEY -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=$HOME/.config/speeddial/gcp-builder-known_hosts"
  rsync -avP -e "$ssh_cmd" "$SSH_USER@$ip:/work/${remote#/work/}" "$dest"
}

main() {
  local cmd="${1:-status}"
  shift || true
  case "$cmd" in
    status)    cmd_status "$@" ;;
    up)        cmd_up "$@" ;;
    down)      cmd_down "$@" ;;
    destroy)   cmd_destroy "$@" ;;
    ssh)       cmd_ssh "$@" ;;
    bootstrap) cmd_bootstrap "$@" ;;
    fetch)     cmd_fetch "$@" ;;
    build)     cmd_build "$@" ;;
    pull)      cmd_pull "$@" ;;
    -h|--help|help)
      sed -n '2,22p' "$0"
      ;;
    *)
      die "Unknown command: $cmd (try: status|up|down|destroy|ssh|bootstrap|fetch|build|pull)"
      ;;
  esac
}

main "$@"
