#!/usr/bin/env bash
# Registers a GitHub repository on this self-hosted runner VM and starts its systemd service.
#
# Usage:
#   sudo register-runner.sh --repo owner/name --token <registration-token> [--slot <N>] [--name <runner-name>] [--labels <extra> | --light]
#
# --light registers a runner labeled only `light`, for short jobs such as the
# Codex review listener, so they never wait behind builds on the android runners.
set -euo pipefail

REPO=""
TOKEN=""
SLOT=""
RUNNER_NAME=""
EXTRA_LABELS=""
LIGHT=false
RUNNER_USER="${RUNNER_USER:-runner}"
RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/var/lib/github-runner}"
RUNNER_DIST_DIR="${RUNNER_DIST_DIR:-/opt/actions-runner-dist}"
SKIP_SYSTEMD="${SKIP_SYSTEMD:-false}"

log() {
  printf '%s register-runner: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

usage() {
  echo "Usage: $0 --repo owner/name --token <token> [--slot <N>] [--name <runner-name>] [--labels <extra> | --light]" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --repo)
      [ $# -ge 2 ] || usage
      REPO="$2"
      shift 2
      ;;
    --token)
      [ $# -ge 2 ] || usage
      TOKEN="$2"
      shift 2
      ;;
    --slot)
      [ $# -ge 2 ] || usage
      SLOT="$2"
      shift 2
      ;;
    --name)
      [ $# -ge 2 ] || usage
      RUNNER_NAME="$2"
      shift 2
      ;;
    --labels)
      [ $# -ge 2 ] || usage
      EXTRA_LABELS="$2"
      shift 2
      ;;
    --light)
      LIGHT=true
      shift
      ;;
    -h|--help)
      usage
      ;;
    *)
      log "error: unknown argument: $1"
      usage
      ;;
  esac
done

if [ -z "$REPO" ] || [ -z "$TOKEN" ]; then
  log "error: --repo and --token are required"
  usage
fi

if ! printf '%s' "$REPO" | grep -Eq '^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$'; then
  log "error: invalid --repo format '$REPO' (expected owner/name)"
  exit 2
fi

if [ -n "$SLOT" ] && ! printf '%s' "$SLOT" | grep -Eq '^[1-9][0-9]*$'; then
  log "error: invalid --slot '$SLOT' (expected positive integer)"
  exit 2
fi

if [ "$LIGHT" = true ] && [ -n "$EXTRA_LABELS" ]; then
  log "error: --light and --labels cannot be combined"
  exit 2
fi

SLUG="${REPO//\//-}"
if [ -n "$SLOT" ]; then
  SLUG="${SLUG}-${SLOT}"
fi
if [ "$LIGHT" = true ]; then
  SLUG="${SLUG}-light"
fi
RUNNER_DIR="${RUNNER_BASE_DIR}/${SLUG}"
if [ -z "$RUNNER_NAME" ]; then
  RUNNER_NAME="$(hostname -s)-${SLUG}"
fi

LABELS="self-hosted,linux,x64,android"
LABEL_FLAGS=()
if [ "$LIGHT" = true ]; then
  # Without --no-default-labels config.sh adds self-hosted,Linux,X64, and
  # jobs asking for those would land here.
  LABELS="light"
  LABEL_FLAGS=(--no-default-labels)
elif [ -n "$EXTRA_LABELS" ]; then
  LABELS="${LABELS},${EXTRA_LABELS}"
fi

finish() {
  local status=$?
  if [ "$status" -eq 0 ]; then
    log "ended: runner ${RUNNER_NAME} registered for ${REPO}"
  else
    log "ended: failed with status $status"
  fi
}
trap finish EXIT

log "started for repo=${REPO} dir=${RUNNER_DIR} name=${RUNNER_NAME}"

if [ ! -d "$RUNNER_DIST_DIR" ] || [ ! -x "$RUNNER_DIST_DIR/config.sh" ]; then
  log "error: runner distribution not found at $RUNNER_DIST_DIR; run provision.sh first"
  exit 1
fi

mkdir -p "$RUNNER_DIR"
cp -a "$RUNNER_DIST_DIR/." "$RUNNER_DIR/"

if [ "$(id -u)" -eq 0 ] && id "$RUNNER_USER" >/dev/null 2>&1; then
  chown -R "$RUNNER_USER:$RUNNER_USER" "$RUNNER_DIR"
  sudo -u "$RUNNER_USER" "$RUNNER_DIR/config.sh" \
    --unattended \
    --replace \
    --url "https://github.com/${REPO}" \
    --token "$TOKEN" \
    --name "$RUNNER_NAME" \
    --labels "$LABELS" \
    "${LABEL_FLAGS[@]}" \
    --work "_work"
else
  "$RUNNER_DIR/config.sh" \
    --unattended \
    --replace \
    --url "https://github.com/${REPO}" \
    --token "$TOKEN" \
    --name "$RUNNER_NAME" \
    --labels "$LABELS" \
    "${LABEL_FLAGS[@]}" \
    --work "_work"
fi

if [ "$SKIP_SYSTEMD" != "true" ]; then
  systemctl enable --now "github-runner@${SLUG}.service"
  systemctl status --no-pager "github-runner@${SLUG}.service" || true
fi
