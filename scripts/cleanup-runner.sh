#!/usr/bin/env bash
# Disk-pressure cleanup for self-hosted GitHub Actions Android runners.
# Runs every 15 minutes via github-runner-cleanup.timer:
#   - Always trims old runner _diag/ and Gradle daemon/ logs.
#   - At DISK_THRESHOLD_PCT (default 75%): prunes stale _work, _work/_temp,
#     and Gradle build-cache / transforms entries.
#   - At EMERGENCY_THRESHOLD_PCT (default 85%): removes idle */build trees
#     and evicts oldest Gradle build-cache-1 entries until usage drops below
#     TARGET_DISK_PCT (default 70%).
# Never touches files modified within the last 60 minutes (in-flight jobs).
set -euo pipefail

RUNNER_BASE_DIR="${RUNNER_BASE_DIR:-/var/lib/github-runner}"
GRADLE_HOME_DIR="${GRADLE_HOME_DIR:-/home/runner/.gradle}"
DISK_THRESHOLD_PCT="${DISK_THRESHOLD_PCT:-75}"
EMERGENCY_THRESHOLD_PCT="${EMERGENCY_THRESHOLD_PCT:-85}"
TARGET_DISK_PCT="${TARGET_DISK_PCT:-70}"
DIAG_MAX_AGE_DAYS="${DIAG_MAX_AGE_DAYS:-3}"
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

is_idle_path() {
  [ -z "$(find "$1" -mmin -60 -print -quit 2>/dev/null)" ]
}

remove_if_idle() {
  local path="$1"
  [ -e "$path" ] || return 0
  if is_idle_path "$path"; then
    rm -rf -- "$path"
  fi
}

log "started (threshold=${DISK_THRESHOLD_PCT}%, emergency=${EMERGENCY_THRESHOLD_PCT}%)"

# 0. Routine housekeeping: prune old runner _diag logs and Gradle daemon logs.
if [ -d "$RUNNER_BASE_DIR" ]; then
  while IFS= read -r diag_dir; do
    [ -d "$diag_dir" ] || continue
    while IFS= read -r -d '' entry; do
      remove_if_idle "$entry"
    done < <(find "$diag_dir" -mindepth 1 -maxdepth 1 -mtime "+${DIAG_MAX_AGE_DAYS}" -mmin +60 -print0)
  done < <(find "$RUNNER_BASE_DIR" -mindepth 2 -maxdepth 2 -type d -name "_diag")
fi
if [ -d "${GRADLE_HOME_DIR}/daemon" ]; then
  find "${GRADLE_HOME_DIR}/daemon" -type f -mtime "+${DIAG_MAX_AGE_DAYS}" -mmin +60 -delete
fi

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

# 1. Prune stale _work files older than WORK_MAX_AGE_DAYS and idle _work/_temp entries.
if [ -d "$RUNNER_BASE_DIR" ]; then
  while IFS= read -r work_dir; do
    [ -d "$work_dir" ] || continue
    log "pruning stale files in $work_dir (older than ${WORK_MAX_AGE_DAYS}d)"
    while IFS= read -r -d '' entry; do
      remove_if_idle "$entry"
    done < <(find "$work_dir" -mindepth 1 -maxdepth 2 -mtime "+${WORK_MAX_AGE_DAYS}" -mmin +60 -print0)
    if [ -d "${work_dir}/_temp" ]; then
      find "${work_dir}/_temp" -mindepth 1 -type f -mmin +60 -delete
      find "${work_dir}/_temp" -mindepth 1 -type d -empty -mmin +60 -delete
    fi
  done < <(find "$RUNNER_BASE_DIR" -mindepth 2 -maxdepth 2 -type d -name "_work")
fi

# 2. Prune stale Gradle build-cache and transform files (Gradle 7/8/9 layouts).
gradle_cache_dirs=(
  "${GRADLE_HOME_DIR}/caches/build-cache-1"
  "${GRADLE_HOME_DIR}/caches/transforms-3"
  "${GRADLE_HOME_DIR}/caches/transforms-4"
)
if [ -d "${GRADLE_HOME_DIR}/caches" ]; then
  while IFS= read -r ver_transforms; do
    [ -d "$ver_transforms" ] || continue
    gradle_cache_dirs+=("$ver_transforms")
  done < <(find "${GRADLE_HOME_DIR}/caches" -mindepth 2 -maxdepth 2 -type d -name "transforms")
fi

for dir in "${gradle_cache_dirs[@]}"; do
  if [ -d "$dir" ]; then
    log "pruning stale Gradle cache in $dir (older than ${GRADLE_MAX_AGE_DAYS}d)"
    while IFS= read -r -d '' entry; do
      remove_if_idle "$entry"
    done < <(find "$dir" -mindepth 1 -maxdepth 1 -mtime "+${GRADLE_MAX_AGE_DAYS}" -mmin +60 -print0)
  fi
done

used="$(disk_used_pct)"
log "post-standard-cleanup disk usage: ${used}%"

# 3. Emergency cleanup when still at or above EMERGENCY_THRESHOLD_PCT.
if [ "$used" -ge "$EMERGENCY_THRESHOLD_PCT" ]; then
  log "disk >= ${EMERGENCY_THRESHOLD_PCT}%; running emergency cleanup (target < ${TARGET_DISK_PCT}%)"

  # 3a. Remove idle build/ directories inside runner _work trees (skip any touched in last 60 min).
  if [ -d "$RUNNER_BASE_DIR" ]; then
    while IFS= read -r build_dir; do
      [ -d "$build_dir" ] || continue
      if is_idle_path "$build_dir"; then
        log "emergency: removing idle build dir $build_dir"
        rm -rf -- "$build_dir"
      fi
    done < <(find "$RUNNER_BASE_DIR" -mindepth 4 -maxdepth 6 \
      \( -name .git -o -name node_modules \) -prune -o \
      -path "*/_work/*" -type d -name "build" -print)
  fi

  # 3b. Evict oldest Gradle build-cache-1 entries (excluding last 60 min) until under TARGET_DISK_PCT.
  bcache="${GRADLE_HOME_DIR}/caches/build-cache-1"
  if [ -d "$bcache" ]; then
    log "emergency: evicting oldest entries from $bcache"
    batch=0
    while IFS= read -r -d '' entry; do
      # Strip leading "<mtime> " prefix emitted by find -printf.
      path="${entry#* }"
      [ -n "$path" ] || continue
      if is_idle_path "$path"; then
        rm -rf -- "$path"
        batch=$((batch + 1))
      fi
      if [ "$batch" -ge 50 ]; then
        batch=0
        used="$(disk_used_pct)"
        if [ -z "${DISK_USED_PCT_OVERRIDE:-}" ] && [ "$used" -lt "$TARGET_DISK_PCT" ]; then
          break
        fi
      fi
    done < <(find "$bcache" -mindepth 1 -maxdepth 1 -mmin +60 -printf '%T@ %p\0' | sort -z -n)
  fi

  # 3c. Vacuum systemd journal when running on a real host.
  if [ -z "${DISK_USED_PCT_OVERRIDE:-}" ] && command -v journalctl >/dev/null 2>&1; then
    journalctl --vacuum-size=200M >/dev/null 2>&1 || log "warning: journalctl vacuum failed"
  fi
fi

after="$(disk_used_pct)"
log "post-cleanup disk usage: ${after}%"
