#!/usr/bin/env bash
# Post-job cleanup hook invoked via ACTIONS_RUNNER_HOOK_JOB_COMPLETED.
# Runs as the unprivileged runner user right after every job completes.
# Always exits 0 so cleanup errors never fail a CI job.
set -uo pipefail

RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/var/lib/github-runner}"
DISK_THRESHOLD_PCT="${DISK_THRESHOLD_PCT:-75}"

log() {
  printf '%s post-job-cleanup: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

disk_used_pct() {
  if [ -n "${DISK_USED_PCT_OVERRIDE:-}" ]; then
    printf '%s\n' "$DISK_USED_PCT_OVERRIDE"
    return 0
  fi
  local target="$RUNNER_BASE_DIR"
  [ -d "$target" ] || target="/"
  df --output=pcent "$target" 2>/dev/null | tail -n 1 | tr -dc '0-9'
}

is_under_base() {
  local base_real path_real
  base_real="$(realpath -m "$RUNNER_BASE_DIR" 2>/dev/null || true)"
  path_real="$(realpath -m "$1" 2>/dev/null || true)"
  [ -n "$base_real" ] && [ -n "$path_real" ] && case "$path_real" in
    "${base_real}/"*) return 0 ;;
    *) return 1 ;;
  esac
}

log "started (threshold=${DISK_THRESHOLD_PCT}%)"

# 1. Always clear this slot's _work/_temp directory.
if [ -n "${RUNNER_TEMP:-}" ] && [ -d "$RUNNER_TEMP" ]; then
  if is_under_base "$RUNNER_TEMP"; then
    if ! find "$RUNNER_TEMP" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
      log "warning: failed to clean RUNNER_TEMP ($RUNNER_TEMP)"
    fi
  else
    log "warning: skipping RUNNER_TEMP outside $RUNNER_BASE_DIR ($RUNNER_TEMP)"
  fi
fi

# 2. Under disk pressure, remove build/ outputs from this job's workspace.
used="$(disk_used_pct)"
if [ -z "$used" ]; then
  log "warning: could not determine disk usage"
  log "ended: ok"
  exit 0
fi

log "current disk usage: ${used}%"
if [ "$used" -ge "$DISK_THRESHOLD_PCT" ] && [ -n "${GITHUB_WORKSPACE:-}" ] && [ -d "$GITHUB_WORKSPACE" ]; then
  if is_under_base "$GITHUB_WORKSPACE"; then
    log "disk >= ${DISK_THRESHOLD_PCT}%; pruning build/ directories in $GITHUB_WORKSPACE"
    if ! find "$GITHUB_WORKSPACE" -maxdepth 3 \
      \( -name .git -o -name node_modules \) -prune -o \
      -type d -name build -exec rm -rf -- {} +; then
      log "warning: failed to prune some build/ directories in $GITHUB_WORKSPACE"
    fi
  else
    log "warning: skipping GITHUB_WORKSPACE outside $RUNNER_BASE_DIR ($GITHUB_WORKSPACE)"
  fi
fi

log "ended: ok"
exit 0
