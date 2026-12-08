#!/usr/bin/env python3
"""Unit tests for mikelward/runners shell scripts.

Standard library only; no sleeps or network calls. Run directly:
python3 scripts/test_runners.py
"""

import os
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPTS = REPO / "scripts"


def run_script(script: Path, args: list, env_extra: dict) -> subprocess.CompletedProcess:
    env = os.environ.copy()
    env.update(env_extra)
    return subprocess.run(
        ["bash", str(script), *args],
        capture_output=True,
        text=True,
        env=env,
        check=False,
    )


def set_age_days(path: Path, days: int) -> None:
    ts = time.time() - days * 86400
    os.utime(path, (ts, ts))


def main() -> int:
    failures: list = []

    def check(name: str, got, want) -> None:
        if got != want:
            failures.append(f"{name}: got {got!r}, expected {want!r}")
        else:
            print(f"ok: {name}")

    # 1. All scripts pass bash -n syntax check.
    for sh in sorted(SCRIPTS.glob("*.sh")):
        res = subprocess.run(["bash", "-n", str(sh)], capture_output=True, text=True)
        check(f"{sh.name} passes bash -n", res.returncode, 0)

    # 2. cleanup-runner.sh: below threshold leaves everything untouched.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "runners" / "mikelward-stopdash" / "_work"
        old_item = work / "stale-job"
        old_item.mkdir(parents=True)
        set_age_days(old_item, 10)

        res = run_script(
            SCRIPTS / "cleanup-runner.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(root / "runners"),
                "GRADLE_HOME_DIR": str(root / "gradle"),
                "DISK_THRESHOLD_PCT": "75",
                "DISK_USED_PCT_OVERRIDE": "50",
            },
        )
        check("cleanup below threshold exits 0", res.returncode, 0)
        check("cleanup below threshold preserves old work", old_item.exists(), True)

    # 3. cleanup-runner.sh: above threshold prunes old items and keeps fresh ones.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "runners" / "mikelward-stopdash" / "_work"
        old_work = work / "stale-dir"
        fresh_work = work / "active-dir"
        old_work.mkdir(parents=True)
        fresh_work.mkdir(parents=True)
        set_age_days(old_work, 5)

        gcache = root / "gradle" / "caches" / "build-cache-1"
        gcache.mkdir(parents=True)
        old_cache = gcache / "old.bin"
        fresh_cache = gcache / "fresh.bin"
        old_cache.write_text("old")
        fresh_cache.write_text("fresh")
        set_age_days(old_cache, 10)

        res = run_script(
            SCRIPTS / "cleanup-runner.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(root / "runners"),
                "GRADLE_HOME_DIR": str(root / "gradle"),
                "DISK_THRESHOLD_PCT": "75",
                "DISK_USED_PCT_OVERRIDE": "85",
                "WORK_MAX_AGE_DAYS": "2",
                "GRADLE_MAX_AGE_DAYS": "7",
            },
        )
        check("cleanup above threshold exits 0", res.returncode, 0)
        check("cleanup removes stale _work entry", old_work.exists(), False)
        check("cleanup keeps active _work entry", fresh_work.exists(), True)
        check("cleanup removes stale gradle cache", old_cache.exists(), False)
        check("cleanup keeps fresh gradle cache", fresh_cache.exists(), True)

    # 4. register-runner.sh: rejects invalid repo format and invokes config.sh with expected flags.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        dist = root / "dist"
        dist.mkdir()
        args_log = root / "config_args.txt"
        config_sh = dist / "config.sh"
        config_sh.write_text(f"#!/usr/bin/env bash\nprintf '%s\\n' \"$@\" > {args_log}\n")
        config_sh.chmod(config_sh.stat().st_mode | stat.S_IXUSR)

        bad = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "not-a-repo", "--token", "tok123"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register rejects invalid repo format", bad.returncode, 2)

        good = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "mikelward/stopdash", "--token", "tok123", "--name", "vm1", "--labels", "netcup"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register succeeds with stub config.sh", good.returncode, 0)
        recorded = args_log.read_text().splitlines()
        check("register passes repo URL", "https://github.com/mikelward/stopdash" in recorded, True)
        check("register passes expected labels", "self-hosted,linux,x64,android,netcup" in recorded, True)
        check("register passes runner name", "vm1" in recorded, True)

    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
