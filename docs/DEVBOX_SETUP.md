# Devbox Setup Guide

## Overview

`devbox` is a Proxmox VM dedicated to AI coding agents (Claude Code, Codex and
the Antigravity CLI, driven through T3 Code) that build personal projects.

This guide covers what sets this VM apart from the other guests, and why:
toolchains, PATH handling, agent MCP servers, automatic updates and system
tuning. Steps every guest shares, such as networking, are done by hand and left
out.

Each config file on the VM has a comment pointing back here, except the JSON
ones, which can't hold comments: `/etc/docker/daemon.json` and the agents' JSON
configs.

| | |
|---|---|
| OS | Ubuntu 26.04 LTS cloud image (`proxmox/templates/ubuntu26-server-vm.sh`) |
| Resources | 12 vCPU, 24 GiB RAM, 100 GB disk, 4 GiB swapfile |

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
| **Agents never see decrypted secrets** | Encrypted files are edited one key at a time with `sops set` / `sops unset` ([AGENTS.md](../AGENTS.md) §3.1). The same rule is in the global agent instructions. The agents' own GitHub token, `GITHUB_PAT`, is the deliberate exception: their GitHub MCP servers need it. |
| **`GITHUB_PAT` lives in T3 Code's service environment** | T3 Code captures only `PATH`-type variables from the shell, and `systemd --user` services don't read shell startup files, so a token that only a shell exports never reaches the agents. MCP configs name the variable, never the token. See [MCP servers](#mcp-servers). |
| **Guard rails for memory and disk** | Agents run builds, browsers and containers unattended. `systemd-oomd`, swap, a journald cap, Docker log rotation and a weekly prune stop one runaway job from taking down the VM. |

## 1. Create the VM

1. Build the template with `proxmox/templates/ubuntu26-server-vm.sh <vmid>` and clone it.
2. Before first boot, set the clone's cloud-init user (`qm set <vmid> --ciuser <user>`)
   and resources, then resize the disk. Otherwise the template's default
   `ubuntu` user is created alongside yours.
3. Add the guest firewall rules from [guest-firewalls.md](../proxmox/guest-firewalls.md).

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

Add each one with the vendor's official instructions, so it updates through
apt (see [Updates](#updates)):

| Package | Instructions |
|---|---|
| `gh` | <https://github.com/cli/cli/blob/trunk/docs/install_linux.md> |
| `mise` | <https://mise.jdx.dev/installing-mise.html> (apt) |
| `google-chrome-stable` | <https://www.google.com/chrome/> (Linux `.deb`, which adds Google's apt repo) |

Chrome is the browser that `chrome-devtools-axi` and the Chrome DevTools MCP
servers drive.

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
| `~/.config/environment.d/995-path.conf` | `systemd --user` at boot, so T3 Code and every agent it starts. **Not** `~/.profile`. |
| `~/.profile` | login shells (`sh -l`, `bash -l`, SSH) |
| `~/.bashrc` | interactive bash, including the shell T3 Code reads `PATH` from |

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
and then `t3 service restart`. Running services keep the PATH they started with.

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

- **Agent CLIs** (Claude Code, Codex, Antigravity `agy`) come from their own
  installers and update themselves, not through apt or mise.
- **Shared instructions and skills:** one `AGENTS.md` and one skills directory,
  kept in a separate repo, serve every agent through symlinks. Upstream skills,
  such as Anthropic's `frontend-design`, are git submodules in that repo, linked
  into its skills directory. Dependabot opens a PR there when upstream moves:
  ```bash
  git clone --recurse-submodules <agents-repo-url> ~/projects/<agents-repo>
  git -C ~/projects/<agents-repo> config submodule.recurse true   # git pull also moves the submodules
  ln -s ~/projects/<agents-repo>/AGENTS.md ~/.claude/CLAUDE.md
  ln -s ~/projects/<agents-repo>/AGENTS.md ~/.codex/AGENTS.md
  ln -s ~/projects/<agents-repo>/AGENTS.md ~/.gemini/GEMINI.md
  ln -s ~/projects/<agents-repo>/AGENTS.md ~/.agents/AGENTS.md
  for d in ~/.claude ~/.codex ~/.agents ~/.gemini/config; do ln -s ~/projects/<agents-repo>/skills "$d/skills"; done
  ```
  agy reads skills from `~/.gemini/config/skills`, not `~/.gemini/skills`. T3
  links its own agy profile's `config/skills` to that path.
- **T3 Code** comes from its own installer and updates itself. It needs linger
  (above) to start at boot:
  ```bash
  curl -fsSL https://t3.codes/install.sh | sh
  t3 up                                  # background service and remote access
  t3 service protect                     # keep the server responsive when agents use up memory
  sudo "$(command -v t3)" browser setup  # libraries and sandbox for T3's browser
  ```
- **Playwright browsers** aren't installed globally. After a Playwright version
  bump, install the browsers from inside the project, so they match its pinned
  version: `pnpm exec playwright install --with-deps chromium`, or the
  playwright-go CLI in Go projects. `--with-deps` adds the OS libraries.
- **Session hooks:** Claude Code (`~/.claude/settings.json`) and Codex
  (`~/.codex/hooks.json`, enabled by `hooks = true` under `[features]` in
  `config.toml`) run `lavish-axi` at `SessionStart`, which tells the agent about
  open Lavish review sessions. Codex asks once to trust a new hook and records
  the approval in `config.toml` as
  `[hooks.state."<path>:session_start:0:0"] trusted_hash`. The hash covers the
  hook's definition, so the entry can be copied from another machine with the
  path changed.
- **Credentials** for sops, GitHub and the agents are restored by hand and are
  not covered here. [MCP servers](#mcp-servers) says where the agents need
  `GITHUB_PAT`.

### MCP servers

Each agent gets the same servers where it supports them. Context7 and
Cloudflare sign in with OAuth; GitHub uses the `GITHUB_PAT` environment
variable.

| Server | Claude Code | Codex | Antigravity |
|---|---|---|---|
| GitHub | `github`, HTTP | `github`, HTTP | `github`, Docker image over stdio |
| Context7 | claude.ai connector | `context7`, OAuth | `context7`, OAuth |
| Chrome DevTools | `chrome-devtools` | — | `chrome-devtools-mcp` |
| Cloudflare | `cloudflare` plugin, OAuth | — | — |

Both Chrome DevTools servers run `chrome-devtools-mcp@latest` with
`--headless=true`, because the VM has no display, and `--isolated=true`, which
gives each session a throwaway profile so parallel agents don't fight over one.

**The GitHub token.** The GitHub servers read `GITHUB_PAT`, so it has to be
exported in two places: T3 Code's service environment, which T3 passes to every
agent it starts (run `t3 service restart` after changing it), and interactive
shells, for agents started from a terminal. How the token is provisioned is
deliberately left out of this guide. Commands run without an interactive shell,
such as `ssh devbox claude mcp list`, don't see it and report `github` as
failed.

**Claude Code.** `claude mcp add` defaults to local scope, which covers a single
project; `--scope user` covers all of them. Claude expands `${GITHUB_PAT}` when
it connects, so the token never lands in `~/.claude.json`:
```bash
claude mcp add-json github '{"type":"http","url":"https://api.githubcopilot.com/mcp","headers":{"Authorization":"Bearer ${GITHUB_PAT}"}}' --scope user
claude mcp add chrome-devtools --scope user -- npx -y chrome-devtools-mcp@latest --headless=true --isolated=true
claude plugin marketplace add cloudflare/skills && claude plugin install cloudflare@cloudflare
```
Sign in to the Cloudflare plugin once with `/mcp` in an interactive session.
Context7 comes from the claude.ai connector, so nothing is configured for it
here.

**Codex:** add this to `~/.codex/config.toml`, then run
`codex mcp login context7` once:
```toml
[mcp_servers.github]
url = "https://api.githubcopilot.com/mcp/"
bearer_token_env_var = "GITHUB_PAT"   # the variable's name, not the token

[mcp_servers.context7]
url = "https://mcp.context7.com/mcp/oauth"
```

**Antigravity:** servers go in `~/.gemini/config/mcp_config.json`. agy doesn't
expand `$VAR` or `${VAR}` in a remote server's headers, so GitHub runs as
GitHub's MCP image over stdio, with the token passed in from the environment:
```json
{
  "mcpServers": {
    "context7": { "serverUrl": "https://mcp.context7.com/mcp/oauth" },
    "github": {
      "command": "sh",
      "args": ["-c", "GITHUB_PERSONAL_ACCESS_TOKEN=\"$GITHUB_PAT\" exec docker run -i --rm -e GITHUB_PERSONAL_ACCESS_TOKEN ghcr.io/github/github-mcp-server"]
    },
    "chrome-devtools-mcp": {
      "command": "npx",
      "args": ["-y", "chrome-devtools-mcp@latest", "--headless=true", "--isolated=true"]
    }
  }
}
```
```bash
docker pull ghcr.io/github/github-mcp-server
```
T3 Code runs agy with its own config and data directories, under
`~/.t3/userdata/providers/antigravity/<hash>/`. Once T3 has created them, link
both back to agy's own, so T3 and a terminal `agy` share the server list and
the OAuth tokens:
```bash
p=$(echo ~/.t3/userdata/providers/antigravity/*/)
ln -sf ~/.gemini/config/mcp_config.json "$p/config/mcp_config.json"
ln -sf ~/.gemini/antigravity-cli/mcp_oauth_tokens.json "$p/antigravity-acp/mcp_oauth_tokens.json"
```
agy only runs MCP OAuth in its interactive terminal UI. Under T3 or `agy -p`, a
server without a token just fails with `Unauthorized`, so sign in to Context7
once in `agy`. The sign-in redirects to a `localhost` callback on devbox: open
the URL in a browser on another machine, then copy the URL of the failed
redirect and `curl` it on devbox.

## 6. Verify

```bash
systemctl --failed; systemctl --user --failed
systemctl list-timers docker-prune.timer; systemctl --user list-timers mise-upgrade.timer
sudo unattended-upgrade --dry-run

# No duplicate PATH entries in a login shell (run over SSH)
bash -lic 'printf "%s\n" "$PATH" | tr ":" "\n" | sort | uniq -d'

# Per-repo versions in a non-interactive shell: in a repo with an .nvmrc,
# node -v prints the pinned version, not the global one
cd ~/projects/<repo> && bash -c 'node -v; pnpm -v; go version; uv --version; sops --version'
chrome-devtools-axi start && chrome-devtools-axi stop

# GITHUB_PAT is exported to T3 Code and to interactive shells: both print 1
# (they read variable names, never values)
tr '\0' '\n' < /proc/"$(systemctl --user show t3code -p MainPID --value)"/environ | cut -d= -f1 | grep -cx GITHUB_PAT
bash -ic 'env | cut -d= -f1 | grep -cx GITHUB_PAT'

# MCP servers, from an interactive shell so GITHUB_PAT is set
bash -ic 'claude mcp list; codex mcp list; agy mcp list'
```

A real check is one T3 thread per agent that makes one read-only call per
server, for example GitHub `get_me`, Context7 `resolve-library-id` and Chrome
DevTools `list_pages`.

## Updates

| What | Updated by | When |
|---|---|---|
| Ubuntu packages (incl. `age`, `ffmpeg`, `ansible-lint`) | unattended-upgrades | daily |
| Chrome, Docker, `gh`, `mise` | unattended-upgrades (`Origins-Pattern`) | daily |
| Node 26.x, pnpm, Go, uv, sops, `*-axi` CLIs | `mise-upgrade.timer` | weekly, Sun 05:00 (up to 30 min later) |
| Project-pinned Node versions | mise `auto_install` | on first use |
| Claude Code, Codex, `agy`, T3 Code | their own updaters | — |
| `chrome-devtools-mcp` | `npx …@latest` | each time a server starts |
| GitHub MCP image (Antigravity) | `docker pull ghcr.io/github/github-mcp-server` | manual |
| Upstream skills in the agents repo (`frontend-design`) | Dependabot PR in that repo; after merging, `git pull` there | PR on weekdays; pull manual |
| Claude plugins (Cloudflare) | `claude plugin marketplace update cloudflare && claude plugin update cloudflare@cloudflare` | manual |
| Playwright browsers | `playwright install` in the project after a version bump | manual |

Kernel updates need a reboot. Automatic reboots are off so running agent
sessions aren't killed; check for `/var/run/reboot-required`.
