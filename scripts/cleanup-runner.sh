#!/usr/bin/env bash
# Disk-pressure cleanup for self-hosted GitHub Actions Android runners.
# Runs daily via github-runner-cleanup.timer; only deletes stale _work and
# Gradle cache entries when disk usage reaches DISK_THRESHOLD_PCT, and never
# touches files modified within the last 60 minutes (in-flight jobs).
set -euo pipefail

RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/var/lib/github-runner}"
GRADLE_HOME_DIR="${GRADLE_HOME_DIR:-/home/runner/.gradle}"
DISK_THRESHOLD_PCT="${DISK_THRESHOLD_PCT:-75}"
WORK_MAX_AGE_DAYS="${WORK_MAX_AGE_DAYS:-2}"
GRADLE_MAX_AGE_DAYS="${GRADLE_MAX_AGE_DAYS:-7}"

log() {
  printf '%s cleanup-runner: %s\n' "$(date -u +%Y-%m-%dT%H:%M:%SZ)" "$*" >&2
}

finish() {
  local status=$?
  if [ "$status" -eq 0 ]; then
    log "ended: ok"
  else
    log "ended: failed with status $status"
  fi
}
trap finish EXIT

disk_used_pct() {
  if [ -n "${DISK_USED_PCT_OVERRIDE:-}" ]; then
    printf '%s\n' "$DISK_USED_PCT_OVERRIDE"
    return 0
  fi
  local target="$RUNNER_BASE_DIR"
  [ -d "$target" ] || target="/"
  df --output=pcent "$target" | tail -n 1 | tr -dc '0-9'
}

log "started (threshold=${DISK_THRESHOLD_PCT}%)"

used="$(disk_used_pct)"
if [ -z "$used" ]; then
  log "error: could not determine disk usage"
  exit 1
fi

log "current disk usage: ${used}%"
if [ "$used" -lt "$DISK_THRESHOLD_PCT" ]; then
  log "below threshold (${DISK_THRESHOLD_PCT}%); nothing to prune"
  exit 0
fi

# 1. Prune stale _work files older than WORK_MAX_AGE_DAYS (and never < 60 min old).
if [ -d "$RUNNER_BASE_DIR" ]; then
  while IFS= read -r work_dir; do
    [ -d "$work_dir" ] || continue
    log "pruning stale files in $work_dir (older than ${WORK_MAX_AGE_DAYS}d)"
    find "$work_dir" -mindepth 1 -maxdepth 2 -mtime "+${WORK_MAX_AGE_DAYS}" -mmin +60 -exec rm -rf {} +
  done < <(find "$RUNNER_BASE_DIR" -mindepth 2 -maxdepth 2 -type d -name "_work")
fi

# 2. Prune stale Gradle build-cache and transform files older than GRADLE_MAX_AGE_DAYS.
for sub in "caches/build-cache-1" "caches/transforms-3" "caches/transforms-4"; do
  dir="${GRADLE_HOME_DIR}/${sub}"
  if [ -d "$dir" ]; then
    log "pruning stale Gradle cache in $dir (older than ${GRADLE_MAX_AGE_DAYS}d)"
    find "$dir" -mindepth 1 -mtime "+${GRADLE_MAX_AGE_DAYS}" -mmin +60 -exec rm -rf {} +
  fi
done

after="$(disk_used_pct)"
log "post-cleanup disk usage: ${after}%"
