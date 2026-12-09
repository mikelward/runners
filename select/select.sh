#!/usr/bin/env bash
set -euo pipefail

raw="${RUNNER_BACKEND:-github}"
backend="$(printf '%s' "$raw" | tr -d '[:space:]' | tr '[:upper:]' '[:lower:]')"
backend="${backend:-github}"

# Fork PRs must stay on GitHub-hosted runners so untrusted code never runs on
# self-hosted VMs or paid third-party runners. Manual dispatches targeting a PR
# number cannot verify fork status here, so fall back to github conservatively.
if [[ "${IS_FORK:-false}" == "true" ]]; then
  backend="github"
fi
if [[ "${EVENT_NAME:-}" == "workflow_dispatch" && -n "${DISPATCH_PR:-}" ]]; then
  backend="github"
fi

case "$backend" in
  ubicloud)
    android_runner='"ubicloud-standard-4"'
    release_runner='"ubicloud-standard-8"'
    linux_runner='"ubicloud-standard-4"'
    gradle_daemon="true"
    ;;
  runson)
    if [[ -z "${RUN_ID:-}" ]]; then
      echo "::warning::RUN_ID is empty for runson backend; falling back to github" >&2
      backend="github"
      android_runner='"ubuntu-latest"'
      release_runner='"ubuntu-latest"'
      linux_runner='"ubuntu-latest"'
      gradle_daemon="false"
    else
      android_runner="\"runs-on=${RUN_ID}/runner=4cpu-linux-x64/extras=s3-cache\""
      release_runner="\"runs-on=${RUN_ID}/runner=8cpu-linux-x64/extras=s3-cache\""
      linux_runner="$android_runner"
      gradle_daemon="true"
    fi
    ;;
  self-hosted)
    android_runner='["self-hosted","linux","x64","android"]'
    release_runner='["self-hosted","linux","x64","android"]'
    linux_runner='["self-hosted","linux","x64","android"]'
    gradle_daemon="true"
    ;;
  blacksmith)
    android_runner='"blacksmith-4vcpu-ubuntu-2404"'
    release_runner='"blacksmith-8vcpu-ubuntu-2404"'
    linux_runner='"blacksmith-4vcpu-ubuntu-2404"'
    gradle_daemon="true"
    ;;
  avrea)
    android_runner='"avrea-ubuntu-24.04-4-vcpu"'
    release_runner='"avrea-ubuntu-24.04-8-vcpu"'
    linux_runner='"avrea-ubuntu-24.04-4-vcpu"'
    gradle_daemon="true"
    ;;
  buildpulse)
    android_runner='"bp-ubuntu-latest-x64-4x"'
    release_runner='"bp-ubuntu-latest-x64-8x"'
    linux_runner='"bp-ubuntu-latest-arm64-4x"'
    gradle_daemon="true"
    ;;
  github)
    android_runner='"ubuntu-latest"'
    release_runner='"ubuntu-latest"'
    linux_runner='"ubuntu-latest"'
    gradle_daemon="false"
    ;;
  *)
    echo "::warning::Unknown CI_RUNNER_BACKEND '$backend', falling back to github" >&2
    backend="github"
    android_runner='"ubuntu-latest"'
    release_runner='"ubuntu-latest"'
    linux_runner='"ubuntu-latest"'
    gradle_daemon="false"
    ;;
esac

{
  echo "backend=${backend}"
  echo "android_runner=${android_runner}"
  echo "release_runner=${release_runner}"
  echo "linux_runner=${linux_runner}"
  echo "gradle_daemon=${gradle_daemon}"
} >> "${GITHUB_OUTPUT:?GITHUB_OUTPUT must be set}"
