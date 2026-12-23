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
- 15-minute tiered disk cleanup timer (`github-runner-cleanup.timer`), `ACTIONS_RUNNER_HOOK_JOB_COMPLETED` post-job hook, Gradle cache retention init script, and a 200 MB `journald` cap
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

One VM can host multiple repositories (each runs its own `github-runner@<repo>.service` and uses ~40 MB idle RAM). On multi-core hosts, pass `--slot 2` to run concurrent jobs for the same repository:

```bash
sudo /usr/local/bin/register-runner.sh --repo mikelward/stopdash --slot 2 --token "$TOKEN"
```

To keep short jobs from waiting behind builds, add a runner labeled only `light` and point those jobs at `runs-on: [light]` (for the Codex review listener, set the repository variable `CODEX_LISTENER_RUNNER` to `["light"]`):

```bash
sudo /usr/local/bin/register-runner.sh --repo mikelward/stopdash --light --token "$TOKEN"
```

### Optional: isolated KVM VM on a Linux workstation

To run self-hosted runners on a personal Linux workstation without exposing host files, your home LAN, or Tailscale to CI jobs, create an isolated Ubuntu 24.04 KVM VM with `nftables` egress filtering:

```bash
sudo ./scripts/create-libvirt-vm.sh --ssh-key ~/.ssh/id_ed25519.pub --vcpus 8 --memory 32768 --disk 200
```

The script creates a dedicated `virbr-ci` bridge, installs persistent `nftables` rules blocking VM traffic to the host, RFC1918 LANs, link-local, and Tailscale (`100.64.0.0/10`), and boots Ubuntu 24.04 with `cloud-init` running `provision.sh` automatically.

### 3. Prove a new VM safely

Before switching `stopdash` over, register `mikelward/runners` on the VM and trigger the **`workflow_dispatch`-only** smoke workflow:

```bash
gh workflow run smoke-runner.yml -R mikelward/runners
```

Because `smoke-runner.yml` only triggers on `workflow_dispatch` (collaborators only), strangers cannot trigger jobs on your VM. Once verified, unregister `mikelward/runners` and register your private repos.

## Runner selection action (`mikelward/runners/select`)

Repositories can switch CI runner backends via a repository variable `CI_RUNNER_BACKEND` (or a `workflow_dispatch` `runner_backend` input) using the composite action in [`select/action.yml`](select/action.yml):

```yaml
- name: Select runner backend
  id: runner
  uses: mikelward/runners/select@main
  with:
    backend: ${{ inputs.runner_backend || vars.CI_RUNNER_BACKEND || 'github' }}
```

Supported values: `github` (default), `ubicloud`, `runson`, `self-hosted`, `blacksmith`, `avrea`, and `buildpulse`. Fork pull requests and PR-targeted manual dispatches always fall back to `github` (`ubuntu-latest`).

## Security

Never attach a persistent self-hosted runner to a **public** repository that accepts `pull_request` / `pull_request_target` workflows from outside contributors. Use self-hosted runners for **private** repositories (or `workflow_dispatch`-only workflows on public repositories).

## Testing

```bash
shellcheck scripts/*.sh select/*.sh
python3 scripts/test_runners.py
```

CI runs both checks, exercises `./select`, and runs a full `ubuntu:24.04` Docker integration test of `scripts/provision.sh --container` on GitHub's free public tier.
