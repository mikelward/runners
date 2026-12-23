#!/usr/bin/env bash
# Idempotent Ubuntu 24.04 provisioner for self-hosted GitHub Actions Android runners.
#
# Usage:
#   sudo ./scripts/provision.sh               # Full VM setup (systemd, UFW, unattended-upgrades)
#   sudo ./scripts/provision.sh --container   # Container mode (skips systemd/UFW for Docker CI tests)
set -euo pipefail

CONTAINER_MODE=false
for arg in "$@"; do
  case "$arg" in
    --container) CONTAINER_MODE=true ;;
    -h|--help)
      echo "Usage: $0 [--container]"
      exit 0
      ;;
    *)
      echo "Unknown argument: $arg" >&2
      exit 2
      ;;
  esac
done

RUNNER_USER="${RUNNER_USER:-runner}"
RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/var/lib/github-runner}"
RUNNER_DIST_DIR="${RUNNER_DIST_DIR:-/opt/actions-runner-dist}"
RUNNER_VERSION="${RUNNER_VERSION:-2.338.2}"
RUNNER_SHA256="${RUNNER_SHA256:-baebf204307bac6193480852732f0aba2ae97b6c5597c244f4d5558390147c40}"
ANDROID_SDK_ROOT="${ANDROID_SDK_ROOT:-/opt/android-sdk}"
CMDLINE_TOOLS_BUILD="${CMDLINE_TOOLS_BUILD:-13114758}"
ANDROID_PLATFORM="${ANDROID_PLATFORM:-platforms;android-37.0}"
NODE_MAJOR="${NODE_MAJOR:-22}"
RAW_BASE_URL="${RAW_BASE_URL:-https://raw.githubusercontent.com/mikelward/runners/main/scripts}"
LOG_DIR="${LOG_DIR:-/var/log/github-runner}"

mkdir -p "$LOG_DIR"
LOG_FILE="$LOG_DIR/provision.log"
TMP_DIR="$(mktemp -d)"

log() {
  printf '%s provision: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" | tee -a "$LOG_FILE" >&2
}

cleanup() {
  local status=$?
  rm -rf "$TMP_DIR"
  if [ "$status" -eq 0 ]; then
    log "ended: success"
  else
    log "ended: failed with status $status (see $LOG_FILE)"
  fi
}
trap cleanup EXIT

log "started (container_mode=$CONTAINER_MODE)"

if [ "$(id -u)" -ne 0 ]; then
  log "error: must run as root"
  exit 1
fi

export DEBIAN_FRONTEND=noninteractive

log "installing base apt packages and OpenJDK 21"
apt-get update -qq
apt-get install -y -qq --no-install-recommends \
  ca-certificates \
  curl \
  git \
  gnupg \
  jq \
  libicu-dev \
  openjdk-21-jdk-headless \
  python3 \
  python3-venv \
  sudo \
  unzip \
  xz-utils \
  zstd

# Install GitHub CLI (gh) from GitHub's official apt repository.
if ! command -v gh >/dev/null 2>&1; then
  log "installing GitHub CLI (gh)"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 4 --retry-delay 2 https://cli.github.com/packages/githubcli-archive-keyring.gpg \
    -o /etc/apt/keyrings/githubcli-archive-keyring.gpg
  chmod go+r /etc/apt/keyrings/githubcli-archive-keyring.gpg
  echo "deb [arch=$(dpkg --print-architecture) signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main" \
    > /etc/apt/sources.list.d/github-cli.list
  apt-get update -qq
  apt-get install -y -qq gh
fi

# Install Node.js 22 from NodeSource if missing or wrong major version.
if ! command -v node >/dev/null 2>&1 || [ "$(node -v | sed 's/^v\([0-9]*\).*/\1/')" -lt "$NODE_MAJOR" ]; then
  log "installing Node.js ${NODE_MAJOR}.x"
  install -m 0755 -d /etc/apt/keyrings
  curl -fsSL --retry 4 --retry-delay 2 https://deb.nodesource.com/gpgkey/nodesource-repo.gpg.key \
    | gpg --dearmor -o /etc/apt/keyrings/nodesource.gpg
  echo "deb [signed-by=/etc/apt/keyrings/nodesource.gpg] https://deb.nodesource.com/node_${NODE_MAJOR}.x nodistro main" \
    > /etc/apt/sources.list.d/nodesource.list
  apt-get update -qq
  apt-get install -y -qq nodejs
fi

# Create dedicated unprivileged runner user.
if ! id "$RUNNER_USER" >/dev/null 2>&1; then
  log "creating user $RUNNER_USER"
  useradd --system --create-home --shell /bin/bash "$RUNNER_USER"
fi

mkdir -p "$RUNNER_BASE_DIR" "$ANDROID_SDK_ROOT"
chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_BASE_DIR" "$ANDROID_SDK_ROOT"

# Install Android SDK command-line tools and base platform.
accept_licenses() {
  local accepted=0
  set +o pipefail
  yes | "$@" --licenses >>"$LOG_FILE" 2>&1 || accepted=$?
  set -o pipefail
  if [ "$accepted" -ne 0 ]; then
    log "warning: sdkmanager --licenses exited with status $accepted"
  fi
}

SDKMANAGER="$ANDROID_SDK_ROOT/cmdline-tools/latest/bin/sdkmanager"
if [ ! -x "$SDKMANAGER" ]; then
  log "installing Android SDK command-line tools into $ANDROID_SDK_ROOT"
  curl -fsSL --retry 4 --retry-delay 2 -o "$TMP_DIR/cmdline-tools.zip" \
    "https://dl.google.com/android/repository/commandlinetools-linux-${CMDLINE_TOOLS_BUILD}_latest.zip"
  unzip -q "$TMP_DIR/cmdline-tools.zip" -d "$TMP_DIR/extracted"
  bootstrap_sdkmanager="$TMP_DIR/extracted/cmdline-tools/bin/sdkmanager"
  accept_licenses "$bootstrap_sdkmanager" --sdk_root="$ANDROID_SDK_ROOT"
  "$bootstrap_sdkmanager" --sdk_root="$ANDROID_SDK_ROOT" "cmdline-tools;latest" >>"$LOG_FILE" 2>&1
fi

log "ensuring Android SDK platform ($ANDROID_PLATFORM) and platform-tools"
accept_licenses "$SDKMANAGER"
"$SDKMANAGER" "$ANDROID_PLATFORM" "platform-tools" >>"$LOG_FILE" 2>&1
chown -R "$RUNNER_USER:$RUNNER_USER" "$ANDROID_SDK_ROOT"

# Download and SHA-256 verify pinned actions/runner distribution.
if [ ! -f "$RUNNER_DIST_DIR/.version" ] || [ "$(cat "$RUNNER_DIST_DIR/.version")" != "$RUNNER_VERSION" ]; then
  log "installing actions/runner v${RUNNER_VERSION} into $RUNNER_DIST_DIR"
  tarball="$TMP_DIR/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
  curl -fsSL --retry 4 --retry-delay 2 -o "$tarball" \
    "https://github.com/actions/runner/releases/download/v${RUNNER_VERSION}/actions-runner-linux-x64-${RUNNER_VERSION}.tar.gz"
  echo "${RUNNER_SHA256}  ${tarball}" | sha256sum -c -
  rm -rf "$RUNNER_DIST_DIR"
  mkdir -p "$RUNNER_DIST_DIR"
  tar xzf "$tarball" -C "$RUNNER_DIST_DIR"
  printf '%s\n' "$RUNNER_VERSION" > "$RUNNER_DIST_DIR/.version"
  chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIST_DIR"
fi

# Install helper scripts from local checkout if present, otherwise fetch from GitHub.
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
install_helper() {
  local name="$1"
  if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/$name" ]; then
    install -m 0755 "$SCRIPT_DIR/$name" "/usr/local/bin/$name"
  else
    curl -fsSL --retry 4 --retry-delay 2 "$RAW_BASE_URL/$name" -o "/usr/local/bin/$name"
    chmod 0755 "/usr/local/bin/$name"
  fi
}
install_helper "register-runner.sh"
install_helper "cleanup-runner.sh"
install_helper "post-job-cleanup.sh"

# Configure Gradle's built-in cache retention for the runner user.
RUNNER_HOME="$(getent passwd "$RUNNER_USER" | cut -d: -f6)"
install -d -m 0755 -o "$RUNNER_USER" -g "$RUNNER_USER" "${RUNNER_HOME}/.gradle" "${RUNNER_HOME}/.gradle/init.d"
cat > "${RUNNER_HOME}/.gradle/init.d/cache-cleanup.gradle" <<'EOF'
// Trim unused Gradle caches automatically on shared self-hosted runners.
gradle.beforeSettings { settings ->
    if (settings.metaClass.respondsTo(settings, 'caches')) {
        settings.caches {
            buildCache.setRemoveUnusedEntriesAfterDays(3)
            createdResources.setRemoveUnusedEntriesAfterDays(7)
            downloadedResources.setRemoveUnusedEntriesAfterDays(14)
            releasedWrappers.setRemoveUnusedEntriesAfterDays(7)
            snapshotWrappers.setRemoveUnusedEntriesAfterDays(3)
        }
    }
}
EOF
chown "$RUNNER_USER:$RUNNER_USER" "${RUNNER_HOME}/.gradle/init.d/cache-cleanup.gradle"
chmod 0644 "${RUNNER_HOME}/.gradle/init.d/cache-cleanup.gradle"

# Write global runner environment file.
cat > /etc/github-runner.env <<EOF
JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64
ANDROID_HOME=${ANDROID_SDK_ROOT}
ANDROID_SDK_ROOT=${ANDROID_SDK_ROOT}
ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/bin/post-job-cleanup.sh
PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${ANDROID_SDK_ROOT}/cmdline-tools/latest/bin:${ANDROID_SDK_ROOT}/platform-tools
EOF
chmod 0644 /etc/github-runner.env

if [ "$CONTAINER_MODE" = false ]; then
  log "configuring unattended-upgrades and UFW"
  apt-get install -y -qq --no-install-recommends unattended-upgrades ufw
  dpkg-reconfigure -f noninteractive unattended-upgrades || true

  cat > /etc/apt/apt.conf.d/51unattended-upgrades-runner <<'EOF'
Unattended-Upgrade::Allowed-Origins {
    "${distro_id}:${distro_codename}";
    "${distro_id}:${distro_codename}-security";
    "${distro_id}:${distro_codename}-updates";
    "${distro_id}ESMApps:${distro_codename}-apps-security";
    "${distro_id}ESM:${distro_codename}-infra-security";
};
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";
Unattended-Upgrade::Automatic-Reboot "true";
Unattended-Upgrade::Automatic-Reboot-Time "04:00";
EOF

  ufw default deny incoming
  ufw default allow outgoing
  if ufw status 2>/dev/null | grep -Eq '22/tcp on tailscale0'; then
    log "preserving tailscale0-only SSH rule in UFW"
  else
    ufw allow 22/tcp
  fi
  ufw --force enable

  log "capping systemd-journald disk usage"
  install -d -m 0755 /etc/systemd/journald.conf.d
  cat > /etc/systemd/journald.conf.d/github-runner.conf <<'EOF'
[Journal]
SystemMaxUse=200M
EOF
  systemctl restart systemd-journald || log "warning: failed to restart systemd-journald"

  log "installing systemd units"
  cat > /etc/systemd/system/github-runner@.service <<EOF
[Unit]
Description=GitHub Actions Runner (%i)
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
User=${RUNNER_USER}
Group=${RUNNER_USER}
EnvironmentFile=/etc/github-runner.env
WorkingDirectory=${RUNNER_BASE_DIR}/%i
ExecStart=${RUNNER_BASE_DIR}/%i/run.sh
Restart=always
RestartSec=10
Nice=10
IOSchedulingClass=best-effort
IOSchedulingPriority=6
KillSignal=SIGTERM
TimeoutStopSec=300
NoNewPrivileges=true
PrivateTmp=true
ProtectSystem=strict
ProtectKernelTunables=true
ProtectKernelModules=true
ProtectControlGroups=true
RestrictSUIDSGID=true
InaccessiblePaths=/root
ReadWritePaths=${RUNNER_BASE_DIR} ${RUNNER_HOME} ${ANDROID_SDK_ROOT} /var/tmp

[Install]
WantedBy=multi-user.target
EOF

  cat > /etc/systemd/system/github-runner-cleanup.service <<EOF
[Unit]
Description=Clean stale GitHub Actions runner caches under disk pressure

[Service]
Type=oneshot
User=root
ExecStart=/usr/local/bin/cleanup-runner.sh
EOF

  cat > /etc/systemd/system/github-runner-cleanup.timer <<EOF
[Unit]
Description=Periodic GitHub Actions runner disk cleanup

[Timer]
OnCalendar=*:0/15
Persistent=true

[Install]
WantedBy=timers.target
EOF

  systemctl daemon-reload
  systemctl enable --now github-runner-cleanup.timer
fi

log "verification: java=$(java -version 2>&1 | head -n1), node=$(node -v), gh=$(gh --version | head -n1)"
