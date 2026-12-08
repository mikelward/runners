# runners

Provisioning and maintenance automation for self-hosted GitHub Actions Android runners on Ubuntu 24.04 VMs (Netcup, Contabo, OVH, Hetzner, or a home machine).

`SPEC.md` is the contract.

## Quick start

### 1. Provision a VM

Either pass [`cloud-init.yaml`](cloud-init.yaml) as user-data when creating an Ubuntu 24.04 VM, or SSH into a fresh Ubuntu 24.04 VM and run:

```bash
curl -fsSL https://raw.githubusercontent.com/mikelward/runners/main/scripts/provision.sh | sudo bash
```

This installs:
- OpenJDK 21 (`openjdk-21-jdk-headless`)
- Android SDK command-line tools + `platform-tools` + `platforms;android-37.0` under `/opt/android-sdk`
- Node.js 22, Python 3, `gh`, `jq`, `git`, `unzip`, `zstd`
- Pinned `actions/runner` (`v2.338.2`, SHA-256 verified) under `/opt/actions-runner-dist`
- `systemd` template unit `github-runner@.service` (one service per repo)
- Daily disk cleanup timer `github-runner-cleanup.timer`
- `unattended-upgrades` and UFW (SSH only)

### 2. Register a repository

Generate a short-lived registration token on your workstation (never store a PAT on the VM):

```bash
TOKEN=$(gh api -X POST repos/mikelward/stopdash/actions/runners/registration-token --jq .token)
```

Then on the VM:

```bash
sudo /usr/local/bin/register-runner.sh --repo mikelward/stopdash --token "$TOKEN"
```

One VM can host multiple repositories (each runs its own `github-runner@<repo>.service` and uses ~40 MB idle RAM).

### 3. Prove a new VM safely

Before switching `stopdash` over, register `mikelward/runners` on the VM and trigger the **`workflow_dispatch`-only** smoke workflow:

```bash
gh workflow run smoke-runner.yml -R mikelward/runners
```

Because `smoke-runner.yml` only triggers on `workflow_dispatch` (collaborators only), strangers cannot trigger jobs on your VM. Once verified, unregister `mikelward/runners` and register your private repos.

## Security

Never attach a persistent self-hosted runner to a **public** repository that accepts `pull_request` / `pull_request_target` workflows from outside contributors. Use self-hosted runners for **private** repositories (or `workflow_dispatch`-only workflows on public repositories).

## Testing

```bash
shellcheck scripts/*.sh
python3 scripts/test_runners.py
```

CI runs both checks plus a full `ubuntu:24.04` Docker integration test of `scripts/provision.sh --container` on GitHub's free public tier.
