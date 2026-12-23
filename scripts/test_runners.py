#!/usr/bin/env python3
"""Unit tests for mikelward/runners shell scripts.

Standard library only; no sleeps or network calls. Run directly:
python3 scripts/test_runners.py
"""

import json
import os
import stat
import subprocess
import sys
import tempfile
import time
from pathlib import Path

REPO = Path(__file__).resolve().parent.parent
SCRIPTS = REPO / "scripts"
SELECT_SCRIPT = REPO / "select" / "select.sh"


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

    # 2. cleanup-runner.sh: below threshold leaves _work untouched, trims old _diag & daemon logs.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "runners" / "mikelward-stopdash" / "_work"
        old_item = work / "stale-job"
        old_item.mkdir(parents=True)
        set_age_days(old_item, 10)

        diag = root / "runners" / "mikelward-stopdash" / "_diag"
        diag.mkdir(parents=True)
        old_diag = diag / "Worker_old.log"
        fresh_diag = diag / "Worker_fresh.log"
        old_diag.write_text("old")
        fresh_diag.write_text("fresh")
        set_age_days(old_diag, 5)

        daemon = root / "gradle" / "daemon" / "8.14"
        daemon.mkdir(parents=True)
        old_daemon = daemon / "daemon-old.out.log"
        old_daemon.write_text("old")
        set_age_days(old_daemon, 5)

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
        check("cleanup trims old _diag log even below threshold", old_diag.exists(), False)
        check("cleanup keeps fresh _diag log", fresh_diag.exists(), True)
        check("cleanup trims old gradle daemon log", old_daemon.exists(), False)

    # 3. cleanup-runner.sh: above threshold prunes old items and Gradle 8/9 transforms, keeps fresh ones.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        work = root / "runners" / "mikelward-stopdash" / "_work"
        old_work = work / "stale-dir"
        fresh_work = work / "active-dir"
        old_temp = work / "_temp" / "old-tmp"
        active_temp = work / "_temp" / "running-task"
        old_work.mkdir(parents=True)
        fresh_work.mkdir(parents=True)
        old_temp.mkdir(parents=True)
        active_temp.mkdir(parents=True)
        active_temp_file = active_temp / "in-progress.log"
        active_temp_file.write_text("active")
        set_age_days(old_work, 5)
        set_age_days(old_temp, 1)
        set_age_days(active_temp, 1)

        gcache = root / "gradle" / "caches" / "build-cache-1"
        gcache.mkdir(parents=True)
        old_cache = gcache / "old.bin"
        fresh_cache = gcache / "fresh.bin"
        old_cache.write_text("old")
        fresh_cache.write_text("fresh")
        set_age_days(old_cache, 10)

        ver_transforms = root / "gradle" / "caches" / "8.14" / "transforms"
        ver_transforms.mkdir(parents=True)
        old_transform = ver_transforms / "old-tx"
        old_transform.mkdir()
        set_age_days(old_transform, 10)

        res = run_script(
            SCRIPTS / "cleanup-runner.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(root / "runners"),
                "GRADLE_HOME_DIR": str(root / "gradle"),
                "DISK_THRESHOLD_PCT": "75",
                "EMERGENCY_THRESHOLD_PCT": "90",
                "DISK_USED_PCT_OVERRIDE": "80",
                "WORK_MAX_AGE_DAYS": "2",
                "GRADLE_MAX_AGE_DAYS": "7",
            },
        )
        check("cleanup above threshold exits 0", res.returncode, 0)
        check("cleanup removes stale _work entry", old_work.exists(), False)
        check("cleanup keeps active _work entry", fresh_work.exists(), True)
        check("cleanup removes idle _work/_temp entry", old_temp.exists(), False)
        check("cleanup spares _work/_temp dir with fresh child file", active_temp_file.exists(), True)
        check("cleanup removes stale gradle cache", old_cache.exists(), False)
        check("cleanup keeps fresh gradle cache", fresh_cache.exists(), True)
        check("cleanup removes stale Gradle 8/9 transforms", old_transform.exists(), False)

    # 3b. cleanup-runner.sh: emergency (>=85%) removes idle build/ dirs and >60m build-cache-1 entries.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        repo_dir = root / "runners" / "mikelward-stopdash" / "_work" / "stopdash" / "stopdash"
        idle_build = repo_dir / "app" / "build"
        active_build = repo_dir / "domain" / "build"
        idle_build.mkdir(parents=True)
        active_build.mkdir(parents=True)
        idle_file = idle_build / "out.apk"
        active_file = active_build / "out.jar"
        idle_file.write_text("apk")
        active_file.write_text("jar")
        set_age_days(idle_file, 1)
        set_age_days(idle_build, 1)

        bcache = root / "gradle" / "caches" / "build-cache-1"
        bcache.mkdir(parents=True)
        idle_entry = bcache / "recent-but-idle.bin"
        fresh_entry = bcache / "in-flight.bin"
        idle_entry.write_text("x")
        fresh_entry.write_text("y")
        set_age_days(idle_entry, 1)

        res = run_script(
            SCRIPTS / "cleanup-runner.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(root / "runners"),
                "GRADLE_HOME_DIR": str(root / "gradle"),
                "DISK_THRESHOLD_PCT": "75",
                "EMERGENCY_THRESHOLD_PCT": "85",
                "DISK_USED_PCT_OVERRIDE": "90",
                "GRADLE_MAX_AGE_DAYS": "7",
            },
        )
        check("emergency cleanup exits 0", res.returncode, 0)
        check("emergency removes idle build dir", idle_build.exists(), False)
        check("emergency spares active build dir (<60m)", active_build.exists(), True)
        check("emergency evicts idle build-cache-1 entry", idle_entry.exists(), False)
        check("emergency spares in-flight build-cache-1 entry", fresh_entry.exists(), True)

    # 3c. post-job-cleanup.sh: clears _work/_temp always, prunes build/ only under pressure, never fails.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        base = root / "runners"
        slot_work = base / "mikelward-stopdash" / "_work"
        runner_temp = slot_work / "_temp"
        ws = slot_work / "stopdash" / "stopdash"
        app_build = ws / "app" / "build"
        git_dir = ws / ".git"
        runner_temp.mkdir(parents=True)
        app_build.mkdir(parents=True)
        git_dir.mkdir(parents=True)
        tmp_file = runner_temp / "leftover.tmp"
        tmp_file.write_text("tmp")
        (app_build / "out.apk").write_text("apk")
        (git_dir / "HEAD").write_text("ref: refs/heads/main\n")

        res_low = run_script(
            SCRIPTS / "post-job-cleanup.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(base),
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_WORKSPACE": str(ws),
                "DISK_THRESHOLD_PCT": "75",
                "DISK_USED_PCT_OVERRIDE": "50",
            },
        )
        check("post-job below threshold exits 0", res_low.returncode, 0)
        check("post-job always clears RUNNER_TEMP", tmp_file.exists(), False)
        check("post-job below threshold keeps app/build", app_build.exists(), True)

        res_high = run_script(
            SCRIPTS / "post-job-cleanup.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(base),
                "RUNNER_TEMP": str(runner_temp),
                "GITHUB_WORKSPACE": str(ws),
                "DISK_THRESHOLD_PCT": "75",
                "DISK_USED_PCT_OVERRIDE": "80",
            },
        )
        check("post-job above threshold exits 0", res_high.returncode, 0)
        check("post-job above threshold removes app/build", app_build.exists(), False)
        check("post-job preserves .git", git_dir.exists(), True)

        outside = root / "outside"
        outside.mkdir()
        outside_file = outside / "keep.txt"
        outside_file.write_text("safe")
        res_out = run_script(
            SCRIPTS / "post-job-cleanup.sh",
            [],
            {
                "RUNNER_BASE_DIR": str(base),
                "RUNNER_TEMP": str(outside),
                "GITHUB_WORKSPACE": str(outside),
                "DISK_USED_PCT_OVERRIDE": "95",
            },
        )
        check("post-job ignores outside paths and exits 0", res_out.returncode, 0)
        check("post-job preserves outside files", outside_file.exists(), True)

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

        bad_slot = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "mikelward/stopdash", "--token", "tok123", "--slot", "0"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register rejects invalid slot", bad_slot.returncode, 2)

        slot2 = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "mikelward/stopdash", "--token", "tok123", "--slot", "2"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register succeeds with --slot 2", slot2.returncode, 0)
        check("register --slot 2 creates isolated dir", (root / "base" / "mikelward-stopdash-2").is_dir(), True)

        light = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "mikelward/stopdash", "--token", "tok123", "--light"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register succeeds with --light", light.returncode, 0)
        recorded = args_log.read_text().splitlines()
        # Only "light": a default or android label would let builds queue on it.
        check("register --light labels it only light", recorded[recorded.index("--labels") + 1], "light")
        check("register --light drops default labels", "--no-default-labels" in recorded, True)
        check("register --light creates its own dir", (root / "base" / "mikelward-stopdash-light").is_dir(), True)

        light_extra = run_script(
            SCRIPTS / "register-runner.sh",
            ["--repo", "mikelward/stopdash", "--token", "tok123", "--light", "--labels", "x"],
            {
                "RUNNER_BASE_DIR": str(root / "base"),
                "RUNNER_DIST_DIR": str(dist),
                "SKIP_SYSTEMD": "true",
            },
        )
        check("register rejects --light with --labels", light_extra.returncode, 2)

    # 5. select/select.sh: syntax and behavioral tests.
    res = subprocess.run(["bash", "-n", str(SELECT_SCRIPT)], capture_output=True, text=True)
    check("select.sh passes bash -n", res.returncode, 0)

    def run_select(env_extra: dict) -> dict:
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp) / "github_output"
            env = {
                "GITHUB_OUTPUT": str(out),
                "RUNNER_BACKEND": "",
                "IS_FORK": "false",
                "EVENT_NAME": "pull_request",
                "DISPATCH_PR": "",
                "RUN_ID": "99999",
            }
            env.update(env_extra)
            r = run_script(SELECT_SCRIPT, [], env)
            if r.returncode != 0:
                raise AssertionError(f"select.sh failed ({r.returncode}): {r.stderr}")
            parsed = {}
            for line in out.read_text().splitlines():
                k, v = line.split("=", 1)
                parsed[k] = v
            return parsed

    cases = [
        (
            "select defaults to github",
            {},
            "github",
            "ubuntu-latest",
            "ubuntu-latest",
            "false",
        ),
        (
            "select ubicloud",
            {"RUNNER_BACKEND": "ubicloud"},
            "ubicloud",
            "ubicloud-standard-4",
            "ubicloud-standard-8",
            "true",
        ),
        (
            "select normalizes case and whitespace",
            {"RUNNER_BACKEND": "  UBICLOUD \n"},
            "ubicloud",
            "ubicloud-standard-4",
            "ubicloud-standard-8",
            "true",
        ),
        (
            "select runson",
            {"RUNNER_BACKEND": "runson", "RUN_ID": "12345"},
            "runson",
            "runs-on=12345/runner=4cpu-linux-x64/extras=s3-cache",
            "runs-on=12345/runner=8cpu-linux-x64/extras=s3-cache",
            "true",
        ),
        (
            "select runson without RUN_ID falls back to github",
            {"RUNNER_BACKEND": "runson", "RUN_ID": ""},
            "github",
            "ubuntu-latest",
            "ubuntu-latest",
            "false",
        ),
        (
            "select self-hosted returns label array",
            {"RUNNER_BACKEND": "self-hosted"},
            "self-hosted",
            ["self-hosted", "linux", "x64", "android"],
            ["self-hosted", "linux", "x64", "android"],
            "true",
        ),
        (
            "select blacksmith",
            {"RUNNER_BACKEND": "blacksmith"},
            "blacksmith",
            "blacksmith-4vcpu-ubuntu-2404",
            "blacksmith-8vcpu-ubuntu-2404",
            "true",
        ),
        (
            "select avrea",
            {"RUNNER_BACKEND": "avrea"},
            "avrea",
            "avrea-ubuntu-24.04-4-vcpu",
            "avrea-ubuntu-24.04-8-vcpu",
            "true",
        ),
        (
            "select buildpulse",
            {"RUNNER_BACKEND": "buildpulse"},
            "buildpulse",
            "bp-ubuntu-latest-x64-4x",
            "bp-ubuntu-latest-x64-8x",
            "true",
        ),
        (
            "select fork PR always falls back to github",
            {"RUNNER_BACKEND": "self-hosted", "IS_FORK": "true"},
            "github",
            "ubuntu-latest",
            "ubuntu-latest",
            "false",
        ),
        (
            "select workflow_dispatch with PR falls back to github",
            {"RUNNER_BACKEND": "ubicloud", "EVENT_NAME": "workflow_dispatch", "DISPATCH_PR": "42"},
            "github",
            "ubuntu-latest",
            "ubuntu-latest",
            "false",
        ),
        (
            "select workflow_dispatch without PR allows backend",
            {"RUNNER_BACKEND": "ubicloud", "EVENT_NAME": "workflow_dispatch", "DISPATCH_PR": ""},
            "ubicloud",
            "ubicloud-standard-4",
            "ubicloud-standard-8",
            "true",
        ),
        (
            "select unknown backend falls back to github",
            {"RUNNER_BACKEND": "bogus"},
            "github",
            "ubuntu-latest",
            "ubuntu-latest",
            "false",
        ),
    ]

    for name, env_extra, want_backend, want_android, want_release, want_daemon in cases:
        got = run_select(env_extra)
        check(f"{name} (backend)", got.get("backend"), want_backend)
        check(f"{name} (android_runner)", json.loads(got["android_runner"]), want_android)
        check(f"{name} (release_runner)", json.loads(got["release_runner"]), want_release)
        want_linux = "bp-ubuntu-latest-arm64-4x" if want_backend == "buildpulse" else want_android
        check(f"{name} (linux_runner)", json.loads(got["linux_runner"]), want_linux)
        check(f"{name} (gradle_daemon)", got.get("gradle_daemon"), want_daemon)

    action_yml = (REPO / "select" / "action.yml").read_text()
    check(
        "select/action.yml guards fork PRs by comparing head.repo.full_name != github.repository",
        "github.event.pull_request.head.repo.full_name != github.repository" in action_yml
        and "head.repo.fork == true" not in action_yml,
        True,
    )

    provision_sh = (SCRIPTS / "provision.sh").read_text()
    for directive in (
        "NoNewPrivileges=true",
        "PrivateTmp=true",
        "ProtectSystem=strict",
        "ProtectKernelTunables=true",
        "ProtectKernelModules=true",
        "ProtectControlGroups=true",
        "RestrictSUIDSGID=true",
        "InaccessiblePaths=/root",
        "ReadWritePaths=${RUNNER_BASE_DIR} ${RUNNER_HOME} ${ANDROID_SDK_ROOT} /var/tmp",
        'Unattended-Upgrade::Automatic-Reboot "true";',
        'Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";',
        '"${distro_id}:${distro_codename}-updates";',
        "22/tcp on tailscale0",
        "ACTIONS_RUNNER_HOOK_JOB_COMPLETED=/usr/local/bin/post-job-cleanup.sh",
        "OnCalendar=*:0/15",
        "SystemMaxUse=200M",
        "cache-cleanup.gradle",
    ):
        check(f"provision.sh sets {directive}", directive in provision_sh, True)

    # 6. create-libvirt-vm.sh: argument validation and --dry-run config generation.
    with tempfile.TemporaryDirectory() as tmp:
        root = Path(tmp)
        pub = root / "id_ed25519.pub"
        pub.write_text("ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAITestKeyForUnitTests user@example\n")

        missing_key = run_script(SCRIPTS / "create-libvirt-vm.sh", ["--dry-run"], {})
        check("create-libvirt-vm rejects missing --ssh-key", missing_key.returncode, 2)

        bad_mem = run_script(
            SCRIPTS / "create-libvirt-vm.sh",
            ["--ssh-key", str(pub), "--memory", "0", "--dry-run"],
            {},
        )
        check("create-libvirt-vm rejects invalid --memory", bad_mem.returncode, 2)

        dry = run_script(
            SCRIPTS / "create-libvirt-vm.sh",
            ["--ssh-key", str(pub), "--name", "ci-vm", "--vcpus", "8", "--memory", "32768", "--dry-run"],
            {},
        )
        check("create-libvirt-vm --dry-run exits 0", dry.returncode, 0)
        check("create-libvirt-vm defaults to 200GiB disk", "disk=200GiB" in dry.stderr, True)
        check("create-libvirt-vm blocks RFC1918 and Tailscale", "100.64.0.0/10" in dry.stdout and "192.168.0.0/16" in dry.stdout, True)
        check("create-libvirt-vm blocks host input on virbr-ci", 'iifname "virbr-ci" drop' in dry.stdout, True)
        check("create-libvirt-vm disables password auth in cloud-init", "PasswordAuthentication no" in dry.stdout, True)
        check("create-libvirt-vm runs provision.sh in cloud-init", "provision.sh" in dry.stdout, True)

    for failure in failures:
        print(f"FAIL: {failure}", file=sys.stderr)
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
