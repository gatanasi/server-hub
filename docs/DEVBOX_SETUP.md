# Devbox Setup Guide

## Overview

`devbox` is a Proxmox VM dedicated to AI coding agents (Claude Code, Codex and
the Antigravity CLI, driven through T3 Code) that build personal projects.

This guide covers the internal setup and the reasoning behind it: toolchains,
PATH handling, automatic updates and system tuning. Creating the VM, networking
and credentials are done by hand and only outlined here.

Each config file on the VM has a comment pointing back here, except
`/etc/docker/daemon.json` (JSON has no comments).

| | |
|---|---|
| OS | Ubuntu 26.04 LTS cloud image (`proxmox/templates/ubuntu26-server-vm.sh`) |
| Resources | 8 vCPU, 16 GiB RAM, 100 GB disk, 4 GiB swapfile |

## Design decisions

| Decision | Why |
|---|---|
| **One version manager, mise, for every toolchain and global CLI** | Node, pnpm, Go, uv, sops and npm-based CLIs get one installer and one updater. Per-repo versions (`.nvmrc`, `package.json` engines) switch automatically, even in the non-interactive `bash -c` shells agents use, which nvm can't do. It replaced nvm and a manual Go tarball install. |
| **mise shims, not `mise activate`** | T3 Code captures `PATH` once from a login shell in `$HOME`. `mise activate` would freeze `$HOME`'s Node version ahead of the shims and break per-repo versions for every agent. Shims resolve the version on each call. |
| **PATH defined in three files kept in sync** | `systemd --user` services (T3 Code and every agent it starts) don't read `~/.profile`. See [PATH](#path-three-files-kept-in-sync). |
| **Everything updates itself** | apt packages, including vendor repos, update through unattended-upgrades. mise tools update through a weekly timer, and the agent CLIs update themselves. See [Updates](#updates). |
| **Global CLIs installed as mise tools** | `npm install -g` and `go install` put binaries in the active runtime's versioned directory, so they disappear on the next upgrade. `mise use -g npm:<pkg>` / `go:<module>` keeps them and updates them. |
| **Encryption at rest on the host** | VM disks live on an encrypted ZFS dataset, so the guest doesn't need LUKS and boots without a passphrase. |
| **Hypervisor firewall, no `ufw`** | The Proxmox guest firewall filters at the virtual NIC ([guest-firewalls.md](../proxmox/guest-firewalls.md)). A second firewall in the guest would duplicate rules and conflict with Docker's iptables management. |
| **Agents never see decrypted secrets** | Encrypted files are edited one key at a time with `sops set` / `sops unset` ([AGENTS.md](../AGENTS.md) §3.1). The same rule is in the global agent instructions. |
| **Guard rails for memory and disk** | Agents run builds, browsers and containers unattended. `systemd-oomd`, swap, a journald cap, Docker log rotation and a weekly prune stop one runaway job from taking down the VM. |

## 1. Create the VM

1. Build the template with `proxmox/templates/ubuntu26-server-vm.sh <vmid>` and clone it.
2. Before first boot, set the clone's cloud-init user (`qm set <vmid> --ciuser <user>`)
   and resources, then resize the disk. Otherwise the template's default
   `ubuntu` user is created alongside yours.
3. The template uses DHCP. Reserve a fixed address for the VM on the router and
   point the `devbox` alias in `cluster.fw` ([firewall.md](../proxmox/firewall.md))
   at it, so the firewall rules that use the alias match.
4. Add the guest firewall rules from [guest-firewalls.md](../proxmox/guest-firewalls.md).

## 2. Base system

```bash
sh proxmox/setup-scripts/base.sh                 # qemu-guest-agent, unattended-upgrades
sudo timedatectl set-timezone Europe/Zurich

# 4 GiB swapfile (also gives systemd-oomd swap pressure to act on)
sudo fallocate -l 4G /swapfile && sudo chmod 600 /swapfile
sudo mkswap /swapfile && sudo swapon /swapfile
echo '/swapfile none swap sw 0 0' | sudo tee -a /etc/fstab

sudo apt-get install -y build-essential ripgrep fd-find fzf unzip zip sqlite3 \
  python3-pip python3-venv tree xclip age ffmpeg libimage-exiftool-perl \
  shellcheck ansible-lint bubblewrap socat systemd-oomd
mkdir -p ~/.local/bin && ln -s /usr/bin/fdfind ~/.local/bin/fd

sh proxmox/setup-scripts/standard-docker.sh      # Docker CE from Docker's apt repo
```

`bubblewrap` and `socat` are what agent sandboxes need. Ubuntu's AppArmor
restriction on unprivileged user namespaces stays enabled: `bwrap` and Chrome
ship AppArmor profiles that allow them.

### Vendor apt repositories

Add each one with the vendor's official instructions. The resulting source
lines are listed so a rebuild can be checked against them.

| Package | Instructions | Source on devbox |
|---|---|---|
| `gh` | <https://github.com/cli/cli/blob/trunk/docs/install_linux.md> | `/etc/apt/sources.list.d/github-cli.list`: `deb [arch=amd64 signed-by=/etc/apt/keyrings/githubcli-archive-keyring.gpg] https://cli.github.com/packages stable main` |
| `mise` | <https://mise.jdx.dev/installing-mise.html> (apt) | `/etc/apt/sources.list.d/mise.list`: `deb [arch=amd64 signed-by=/etc/apt/keyrings/mise-archive-keyring.gpg] https://mise.jdx.dev/deb stable main` |
| `google-chrome-stable` | <https://www.google.com/chrome/> (Linux `.deb`) | `/etc/apt/sources.list.d/google-chrome.sources`, managed by the Chrome package; `/etc/default/google-chrome` sets `repo_add_once="false"` so it doesn't add a duplicate source |

Chrome is the browser `chrome-devtools-axi` drives.

## 3. System configuration files

`/etc/sysctl.d/99-devbox.conf` (apply with `sudo sysctl --system`). File
watchers in dev servers and agents need more inotify capacity than the default:
```ini
fs.inotify.max_user_watches = 524288
fs.inotify.max_user_instances = 1024
vm.swappiness = 10
vm.vfs_cache_pressure = 50
```

`/etc/systemd/journald.conf.d/99-devbox.conf` (then `sudo systemctl restart systemd-journald`):
```ini
[Journal]
SystemMaxUse=500M
```

`/etc/apt/apt.conf.d/51unattended-upgrades-devbox`: cleanup, plus automatic
updates from the vendor repos. The origins come from the `release` lines of
`apt-cache policy`.
```text
Unattended-Upgrade::Remove-Unused-Kernel-Packages "true";
Unattended-Upgrade::Remove-Unused-Dependencies "true";

Unattended-Upgrade::Origins-Pattern {
    "origin=Google LLC,archive=stable";
    "origin=Docker,archive=${distro_codename},label=Docker CE";
    "origin=gh,codename=stable";
    "origin=mise repository,archive=stable";
};
```
A Docker update restarts `dockerd`, so running dev containers restart too.

`/etc/ssh/sshd_config.d/99-hardening.conf` (check with `sudo sshd -t`, then
`sudo systemctl reload ssh`). This only limits inbound sessions; agents run
locally and aren't affected. TCP forwarding stays on for port forwarding to dev
servers.
```text
PermitRootLogin no
AllowUsers <user>
AllowAgentForwarding no
X11Forwarding no
MaxAuthTries 3
ClientAliveInterval 300
ClientAliveCountMax 2
```

`/etc/docker/daemon.json` (then `sudo systemctl restart docker`):
```json
{
  "log-driver": "json-file",
  "log-opts": { "max-size": "10m", "max-file": "3" }
}
```

`/etc/systemd/system/docker-prune.service` and `.timer` (enable with
`sudo systemctl enable --now docker-prune.timer`):
```ini
[Unit]
Description=Prune unused Docker images and build cache older than 7 days
After=docker.service
Requires=docker.service

[Service]
Type=oneshot
ExecStart=/usr/bin/docker builder prune --force --filter until=168h
ExecStart=/usr/bin/docker image prune --force --filter until=168h
```
```ini
[Unit]
Description=Weekly Docker builder and dangling image prune

[Timer]
OnCalendar=Sun *-*-* 04:00:00
RandomizedDelaySec=15m
Persistent=true

[Install]
WantedBy=timers.target
```

`systemd-oomd` needs no config. Ubuntu's defaults already watch the user's
`user@<uid>.service`, which is where T3 Code and every agent process run.

## 4. User environment

### PATH: three files kept in sync

| File | Read by |
|---|---|
| `~/.config/environment.d/995-path.conf` | `systemd --user` at boot, so `t3code.service` and every agent it starts. **Not** `~/.profile`. |
| `~/.profile` | login shells (`sh -l`, `bash -l`, SSH) |
| `~/.bashrc` | interactive bash, including T3's `bash -lic` PATH probe |

All three give the same order: mise shims, `~/.local/bin`, the system
directories, then `~/go/bin`. `995-path.conf`:
```ini
PATH=${HOME}/.local/share/mise/shims:${HOME}/.local/bin:${PATH:-/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin}:${HOME}/go/bin
```

`~/.profile` and `~/.bashrc` end with the same block. In `~/.profile` it
replaces the stock `$HOME/bin` and `$HOME/.local/bin` blocks. Each entry is
added only when it's missing, so `.profile` sourcing `.bashrc`, or sourcing
either file again, doesn't duplicate it:
```sh
# devbox setup and rationale: server-hub docs/DEVBOX_SETUP.md
# Same block in ~/.profile and ~/.bashrc. Keep it in sync with
# ~/.config/environment.d/995-path.conf, which systemd --user services read instead.
for _d in "$HOME/.local/bin" "$HOME/.local/share/mise/shims"; do
    case ":$PATH:" in *":$_d:"*) ;; *) PATH="$_d:$PATH" ;; esac
done
unset _d
case ":$PATH:" in *":$HOME/go/bin:"*) ;; *) PATH="$PATH:$HOME/go/bin" ;; esac
export PATH
```

After changing `995-path.conf`, reboot, or run `systemctl --user set-environment PATH=…`
and then `systemctl --user restart t3code.service`. Running services keep the
PATH they started with.

### mise

`~/.config/mise/config.toml`, then `mise install`:
```toml
[settings]
idiomatic_version_file_enable_tools = ["node"]  # read .nvmrc / package.json engines

[settings.go]
set_gobin = false   # `go install` -> ~/go/bin, survives Go upgrades

[tools]
go = "latest"
node = "26"
"npm:chrome-devtools-axi" = "latest"
"npm:gh-axi" = "latest"
"npm:lavish-axi" = "latest"
pnpm = "latest"
sops = "latest"
uv = "latest"
```

Project-pinned Node versions are installed the first time a shim needs them
(mise's `auto_install` is on by default).

As a safety net, `~/.npmrc` sends a stray `npm i -g` to `~/.local` instead of
the versioned mise Node directory. Those installs persist, but nothing updates them:
```ini
allow-scripts=pnpm
prefix=${HOME}/.local
```

`~/.config/systemd/user/mise-upgrade.service` and `.timer` keep the global tools
current. `--global` leaves project pins alone, and mise removes replaced
versions after a 24-hour grace period.
```ini
[Unit]
Description=Upgrade mise-managed global tools

[Service]
Type=oneshot
WorkingDirectory=%h
ExecStart=/usr/bin/mise upgrade --global --yes
Nice=10
```
```ini
[Unit]
Description=Weekly upgrade of mise-managed global tools

[Timer]
OnCalendar=Sun *-*-* 05:00:00
RandomizedDelaySec=30m
Persistent=true

[Install]
WantedBy=timers.target
```
```bash
sudo loginctl enable-linger "$USER"     # user units (T3, timers) run without a login session
systemctl --user daemon-reload && systemctl --user enable --now mise-upgrade.timer
```

### Shell and git

- `~/.bashrc`: `HISTSIZE=5000`, `HISTFILESIZE=5000`.
- `git config --global init.defaultBranch main`, `git config --global fetch.prune true`.

## 5. Agents, T3 Code and project tooling

- **Agent CLIs** install into `~/.local/bin` with their own installers and
  update themselves, not through apt or mise: Claude Code (native install),
  Codex (standalone) and Antigravity (`agy`).
- **Shared instructions and skills:** one `AGENTS.md` and one skills directory,
  kept in a separate repo, serve every agent through symlinks:
  ```bash
  ln -s ~/projects/ai/AGENTS.md ~/.claude/CLAUDE.md
  ln -s ~/projects/ai/AGENTS.md ~/.codex/AGENTS.md
  ln -s ~/projects/ai/AGENTS.md ~/.gemini/GEMINI.md
  ln -s ~/projects/ai/AGENTS.md ~/.agents/AGENTS.md
  for d in ~/.claude ~/.codex ~/.agents; do ln -s ~/projects/ai/skills "$d/skills"; done
  ```
- **T3 Code** installs under `~/.t3` with its own installer. `t3 up` creates
  the user unit `t3code.service` and `90-t3code-protect.conf` drop-ins that
  reserve memory for T3 and SSH and lower their OOM scores. `t3 update`
  rewrites the unit for each new version, so none of these files are written
  by hand. The server listens on localhost only and needs linger (above) to
  start at boot.
- **Playwright browsers** follow each project's pinned version (`--with-deps`
  installs the OS libraries):
  ```bash
  cd ~/projects/first-bite/e2e && pnpm exec playwright install --with-deps chromium webkit
  cd ~/projects/car-price-tracker/backend && go run github.com/mxschmitt/playwright-go/cmd/playwright install --with-deps chromium
  ```
- **Credentials** for sops, GitHub and the agents are restored by hand and are
  not covered here.

## 6. Verify

```bash
systemctl --failed; systemctl --user --failed
systemctl list-timers docker-prune.timer; systemctl --user list-timers mise-upgrade.timer
sudo unattended-upgrade --dry-run

# No duplicate PATH entries in a login shell
bash -lic 'printf "%s\n" "$PATH" | tr ":" "\n" | sort | uniq -d'

# Per-repo versions in a non-interactive shell (this repo pins Node 24 in .nvmrc)
cd ~/projects/shinydetailing && bash -c 'node -v; pnpm -v; go version; uv --version; sops --version'
chrome-devtools-axi start && chrome-devtools-axi stop
```

## Updates

| What | Updated by | When |
|---|---|---|
| Ubuntu packages (incl. `age`, `ffmpeg`, `ansible-lint`) | unattended-upgrades | daily |
| Chrome, Docker, `gh`, `mise` | unattended-upgrades (`Origins-Pattern`) | daily |
| Node 26.x, pnpm, Go, uv, sops, `*-axi` CLIs | `mise-upgrade.timer` | weekly, Sun 05:00 (up to 30 min later) |
| Project-pinned Node versions | mise `auto_install` | on first use |
| Claude Code, Codex, `agy`, T3 Code | their own updaters | — |
| Playwright browsers | `playwright install` in the project after a version bump | manual |

Kernel updates need a reboot. Automatic reboots are off so running agent
sessions aren't killed; check for `/var/run/reboot-required`.
