# SealTab

[![CI](https://github.com/immortanjoe/sealtab/actions/workflows/ci.yml/badge.svg)](https://github.com/immortanjoe/sealtab/actions/workflows/ci.yml)
[![Release](https://img.shields.io/github/v/release/immortanjoe/sealtab)](https://github.com/immortanjoe/sealtab/releases)
[![License: MITNC-1.0](https://img.shields.io/badge/License-MITNC--1.0-red.svg)](LICENSE)

[English](README.md) | [简体中文](README.zh-CN.md)

**SealTab** is a featherweight, fail-closed containerized Chromium environment for macOS (built with OrbStack / Docker + Mihomo TUN).

It isolates your browsing session inside a minimal Linux container and forces all outbound traffic through a Mihomo proxy tunnel—so you get VM-grade process and network separation without running a heavy desktop virtual machine. Both container images natively support Apple Silicon (`linux/arm64`) and Intel (`linux/amd64`).

## Why SealTab?

- **Featherweight & Apple Silicon Native**: Runs on OrbStack's native Apple Virtualization micro-VM with native `arm64` images (no Rosetta emulation) and near-zero idle overhead.
- **Fail-Closed Proxy Isolation**: Chromium shares the network namespace (`network_mode: service:mihomo`) of a Mihomo TUN container with no `DIRECT` fallback. If the proxy stops or drops, traffic halts immediately instead of leaking to the host network.
- **IPv6 & DNS Leak Protection**: Disables IPv6 at the container sysctl level and resolves DNS inside the tunnel via Fake-IP + DoH, with bootstrap `proxy-server-nameserver` for resolving proxy node domains.
- **Built-in Proxy Dashboard**: Exposes Mihomo's Web UI (MetacubeXD) on `127.0.0.1:9090/ui` so you can switch nodes, test latency, and inspect connections from your browser (`sealtab ui`).
- **Minimal Host Footprint**: Browser cookies, extensions, history, and processes stay confined to the container. Wipe everything in one command with `sealtab wipe` while keeping your shared download/upload folder intact.

## Prerequisites

- macOS (Apple Silicon or Intel) with [OrbStack](https://orbstack.dev/) (recommended) or Docker Desktop:
  ```bash
  brew install --cask orbstack
  open -a OrbStack
  ```
- A proxy node supported by [Mihomo](https://github.com/MetaCubeX/mihomo) (fully compatible with Clash Verge / Mihomo `proxies:` configs, including Shadowsocks, VLESS, Trojan, Hysteria2, WireGuard, etc.).

## Quick Start

1. Clone the repository and link the CLI:
   ```bash
   git clone https://github.com/immortanjoe/sealtab.git
   cd sealtab
   chmod +x bin/sealtab
   ln -sf "$(pwd)/bin/sealtab" /opt/homebrew/bin/sealtab
   ```
   *(On Intel Macs, link to `/usr/local/bin/sealtab` instead.)*

2. Initialize your local configuration:
   ```bash
   sealtab init
   ```

3. Edit `~/.sealtab/mihomo/config.yaml` and replace the placeholder node under `proxies:` with your own node credentials.

4. Start SealTab and verify egress isolation:
   ```bash
   sealtab up
   sealtab check
   sealtab open
   ```
   *(If audio, clipboard, or WebCodecs require HTTPS in your browser, open `https://127.0.0.1:3001` instead and accept the local self-signed certificate. Run `sealtab ui` to open the Mihomo dashboard.)*

## File Transfer

SealTab mounts `~/.sealtab/shared` on your host directly to `/config/Downloads` inside the Chromium container:

- **Download**: Files downloaded in Chromium are saved directly to `~/.sealtab/shared` on macOS.
- **Upload**: Copy any file into `~/.sealtab/shared` on macOS, then pick it from `/config/Downloads` in Chromium's file upload dialog.
- **Safe Wipe**: Running `sealtab wipe` clears `~/.sealtab/profile` (cookies, history, cache) without touching `~/.sealtab/shared`.

## CLI Reference

| Command | Description |
| :--- | :--- |
| `sealtab init` | Create `~/.sealtab` and copy the fail-closed Mihomo template |
| `sealtab up` | Start Mihomo proxy and Chromium containers |
| `sealtab down` | Stop and remove containers (keeps config, profile, and shared files) |
| `sealtab open` | Open `http://127.0.0.1:3000` in your host browser |
| `sealtab ui` | Open the Mihomo Web UI (`http://127.0.0.1:9090/ui`) in your host browser |
| `sealtab check` | Query egress IP from inside the Chromium container |
| `sealtab status` | Show container health and status |
| `sealtab logs [service]` | Stream logs from `mihomo` or `chromium` |
| `sealtab wipe` | Stop containers and erase browser profile (preserves `~/.sealtab/shared`) |

### Environment Variables

| Variable | Default | Description |
| :--- | :--- | :--- |
| `SEALTAB_HOME` | `~/.sealtab` | Directory storing Mihomo config, browser profile, and `shared/` exchange folder |
| `SEALTAB_PORT` | `3000` | Localhost HTTP port for Selkies Web UI browser access |
| `SEALTAB_HTTPS_PORT` | `3001` | Localhost HTTPS port for Selkies Web UI browser access (WebCodecs / audio) |
| `SEALTAB_UI_PORT` | `9090` | Localhost port for Mihomo Web UI dashboard |
| `SEALTAB_TZ` | `Asia/Shanghai` | Container timezone |

## Isolation Scope

SealTab provides container-level isolation for browser processes, local storage (cookies, cache, history), and outbound network namespaces. It operates strictly within standard container boundaries and does not alter host OS permissions or system-level visibility.

## License

MITNC-1.0 (MIT + NO CLAUDE) © SealTab Contributors — see [LICENSE](LICENSE).
