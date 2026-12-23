# runners Specification

## Purpose

Provide repeatable, low-maintenance provisioning and cleanup for Ubuntu 24.04 self-hosted GitHub Actions runners sized for Android/Gradle/Compose builds (typically 8+ vCPU, 16+ GB RAM).

## Runner contract

- **OS**: Ubuntu 24.04 LTS (`x86_64`).
- **Labels**: every registered runner carries `self-hosted,linux,x64,android` (plus optional extra labels via `--labels`), except one registered with `--light`, which carries only `light` so build jobs never queue on it. A light runner lives in `<repo-slug>-light` and serves short jobs such as the Codex review listener.
- **Environment**:
  - `JAVA_HOME=/usr/lib/jvm/java-21-openjdk-amd64`
  - `ANDROID_HOME=/opt/android-sdk`
  - `ANDROID_SDK_ROOT=/opt/android-sdk`
  - `ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/bin/post-job-cleanup.sh`
  - `PATH` includes `$ANDROID_HOME/cmdline-tools/latest/bin` and `$ANDROID_HOME/platform-tools`
  - `gh`, `jq`, `node` (v22), `python3`, `git`, `unzip`, `zstd` on `PATH`.
- **Service layout**:
  - Unprivileged user `runner` owns `/var/lib/github-runner/<repo-slug>` and `/opt/android-sdk`.
  - Each registered repository runs as `github-runner@<repo-slug>.service`, restarting on failure with a 10s delay, at lowered CPU/I/O priority (`Nice=10`, `IOSchedulingClass=best-effort`, `IOSchedulingPriority=6`) so interactive SSH sessions stay responsive during builds.
  - Registration uses a short-lived GitHub registration token; no long-lived GitHub PAT is stored on the VM.
- **Disk hygiene**:
  - `post-job-cleanup.sh` runs via `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` after every job (always exiting 0 so cleanup errors never fail a job): it clears that slot's `_work/_temp` and, when disk usage is at or above `DISK_THRESHOLD_PCT` (default `75`), removes `build/` directories in that job's workspace.
  - `github-runner-cleanup.timer` runs every 15 minutes (`OnCalendar=*:0/15`).
  - `cleanup-runner.sh` always trims `_diag/` and Gradle `daemon/` logs older than `DIAG_MAX_AGE_DAYS` (default `3`), never touching files modified within the last 60 minutes (in-flight jobs).
  - At or above `DISK_THRESHOLD_PCT` (default `75`), `cleanup-runner.sh` removes stale `_work` directories older than `WORK_MAX_AGE_DAYS` (default `2`), idle `_work/_temp` entries, and Gradle caches (`build-cache-1`, `transforms-*`, and `<version>/transforms`) older than `GRADLE_MAX_AGE_DAYS` (default `7`).
  - At or above `EMERGENCY_THRESHOLD_PCT` (default `85`), `cleanup-runner.sh` also removes idle `build/` directories under `_work` and evicts oldest `caches/build-cache-1` entries until disk usage drops below `TARGET_DISK_PCT` (default `70`), and vacuums `systemd-journald` to 200M.
  - `/home/runner/.gradle/init.d/cache-cleanup.gradle` configures Gradle's built-in cache retention, and `/etc/systemd/journald.conf.d/github-runner.conf` caps `SystemMaxUse=200M`.
- **Logging**:
  - Every script logs start, completion (with exit status), and errors to stderr/systemd journal (and `/var/log/github-runner/` when running on a VM).

## Security

- Self-hosted runners are intended for **private** repositories owned by the maintainer, or **`workflow_dispatch`-only** workflows on public repositories.
- UFW denies all inbound traffic except SSH (`22/tcp`).
- `unattended-upgrades` is enabled for security patches.
- `actions/runner` downloads are pinned by version and verified against their SHA-256 checksum.

## Runner selector action (`select/`)

- Composite action `mikelward/runners/select@main` maps `inputs.backend` (`github`, `ubicloud`, `runson`, `self-hosted`, `blacksmith`, `avrea`, `buildpulse`) to JSON-encoded `android_runner`, `release_runner`, and `linux_runner` `runs-on` values plus `backend` and `gradle_daemon` outputs. `linux_runner` may use ARM64 (e.g. `bp-ubuntu-latest-arm64-4x` on `buildpulse`) for arch-neutral jobs while `android_runner` and `release_runner` stay x86_64.
- Empty or unknown backends fall back to `github` (`"ubuntu-latest"`, `gradle_daemon=false`).
- Fork pull requests (`github.event.pull_request.head.repo.fork == true`) and `workflow_dispatch` runs with a non-empty `dispatch-pr` input always fall back to `github`.
- `runson` without a non-empty `RUN_ID` falls back to `github`.

## Verification

- `shellcheck scripts/*.sh select/*.sh` passes with zero warnings.
- `python3 scripts/test_runners.py` verifies script behavior (cleanup thresholds, registration validation, runner selector backends and fallbacks).
- GitHub Actions CI runs `scripts/provision.sh --container` inside a clean `ubuntu:24.04` container and smoke-tests `./select`.
