# VPN Hub: a free VPN manager for Mac and Windows

[![Latest release](https://img.shields.io/github/v/release/bereket-09/vpn-hub?label=download&sort=semver)](https://github.com/bereket-09/vpn-hub/releases/latest)
[![Platforms](https://img.shields.io/badge/platforms-macOS%2014%2B%20%7C%20Windows%2010%2F11-blue)](https://github.com/bereket-09/vpn-hub/releases/latest)
[![License: MIT](https://img.shields.io/badge/license-MIT-green)](LICENSE)

**VPN Hub** is a free and open source desktop app that manages **multiple VPN connections** from one window,
on macOS and Windows. It is a GUI for **OpenConnect** (Cisco AnyConnect, Pulse/Ivanti, Fortinet, Juniper and
GlobalProtect servers), **WireGuard**, **Cloudflare WARP / Zero Trust**, the **Palo Alto GlobalProtect** app and
**NetBird**, and it can open and close any other VPN app (FortiClient, SecoClient, ...). It connects and
disconnects each VPN for you, shows live status, warns about route clashes, checks that the servers behind
each VPN answer, draws where your traffic goes on a world map, and keeps each connection's notes, steps and
contacts next to it. A setup window installs the VPN clients you need, so new teammates only add their
connections (or import a profile) and click Connect.

It pairs well with [RohaXterm](https://github.com/bereket-09/RohaXterm) (formerly TermDeck), an SSH session manager from the same
author: connect the VPN in VPN Hub, then open the servers behind it in RohaXterm.

![VPN Hub on macOS](docs/screenshots/mac-detail.png)

## Download
| Platform | File | |
|---|---|---|
| **macOS** 14 Sonoma or newer (Apple silicon and Intel) | `VPN-Hub-<version>-mac.dmg` | [Download from the latest release](https://github.com/bereket-09/vpn-hub/releases/latest) |
| **Windows** 10 / 11 (x64) | `VPN-Hub-<version>-windows-x64-setup.exe` | [Download from the latest release](https://github.com/bereket-09/vpn-hub/releases/latest) |

Each file has a `.sha256` next to it (`shasum -a 256 -c <file>.sha256` to check it).
The builds are not signed by Apple or Microsoft yet, so the first open needs one extra click:
- **macOS**: open the DMG, drag VPN Hub onto Applications, then right-click VPN Hub → Open → Open
  (or System Settings → Privacy & Security → *Open Anyway*). Only the first time.
- **Windows**: SmartScreen says "Windows protected your PC": click *More info* → *Run anyway*. The installer
  asks for admin rights once, to install the VPN Hub Helper service.

You also need the VPN clients for the types you use (OpenConnect, WireGuard, ...); the setup window offers to
install them. See [Supported VPN clients](#supported-vpn-clients-openconnect-anyconnect-globalprotect-wireguard-warp-netbird).

## Features: one app for all your VPN connections
- **One list for every VPN**: WireGuard, Cloudflare WARP, OpenConnect (AnyConnect, Pulse/Ivanti, Fortinet,
  GlobalProtect protocols), GlobalProtect, NetBird and any other VPN app.
- **Connect in the app**: background clients run hidden; when one asks for a password, code or token, the
  question appears in the app and the answer is never saved.
- **Live status** from the system's network interfaces and routing table: connected, connecting, waiting
  for approval, dropped. Optional auto-reconnect and notifications.
- **Route-clash and full-tunnel warnings** before two VPNs fight over the same networks.
- **Reachability probes** for each VPN's servers (TCP port or ping) and latency in the sidebar.
- **World map** with your public IP's city and an arc to the VPN's site.
- **Notes per connection**: access details (never passwords), servers, links, contacts, steps, tips, history.
- **Setup window** (first run, or *Set up* later): pick your VPN types, install the clients, add connections,
  choose start-at-login and notifications.
- **Profiles**: export a connection as a `.vpnhub` file and hand it to a teammate (no passwords inside).
- **Tray / menu bar**: closing the window keeps VPN Hub running so it can watch and reconnect.
- **Quick switcher** (Cmd/Ctrl+K) and keyboard shortcuts.

## Gallery
| macOS | Windows |
|---|---|
| ![Access tab](docs/screenshots/mac-access.png) | ![Connected](docs/screenshots/windows-connected.png) |
| ![Servers tab](docs/screenshots/mac-servers.png) | ![Password prompt in the app](docs/screenshots/windows-prompt.png) |
| ![Editor](docs/screenshots/mac-editor.png) | ![Setup: install clients](docs/screenshots/windows-setup-install.png) |

All screenshots use made-up connections, documentation IPs and a fake public IP.

## Supported VPN clients (OpenConnect, AnyConnect, GlobalProtect, WireGuard, WARP, NetBird)
Each connection has a type. The type says which client VPN Hub drives and which details it needs.

| Type | macOS | Windows | Setup installs it with |
|---|---|---|---|
| **WireGuard** | macOS VPN service: `scutil --nc start/stop <tunnel>` | `wireguard.exe /installtunnelservice` through the VPN Hub helper; status from the `WireGuardTunnel$<name>` service | Mac App Store · winget `WireGuard.WireGuard` |
| **Cloudflare WARP / Zero Trust** | `warp-cli` (team enrolment, connect, status) | `warp-cli.exe` | Cloudflare pkg · winget `Cloudflare.Warp` |
| **OpenConnect** (AnyConnect, Pulse/Ivanti, Fortinet, Juniper, GlobalProtect protocols) | `sudo openconnect …` in a real terminal (PTY); sudo, password and token prompts are answered in the app | `openconnect.exe` run by the helper service; prompts answered in the app | Homebrew · OpenConnect download page |
| **GlobalProtect** | Drives the GlobalProtect app with AppleScript (needs Accessibility permission) | Sets the portal in the GlobalProtect settings and starts PanGPA; status from the PANGP adapter | Your company's portal (`getmsi.esp` / pkg) |
| **NetBird** | `netbird up --management-url …`, browser sign-in; status used for detection and pending approval | `netbird.exe` | Homebrew · winget `Netbird.Netbird` |
| **Other VPN app** (e.g. SecoClient, FortiClient) | Opens and quits the app; you sign in there | Starts the app, `taskkill` to stop | An installer file you choose |

**Detection** (macOS): utun/gpd/ipsec interfaces (`ifconfig`) plus the routing table (`netstat`) give the live
status and the route-clash and full-tunnel warnings. On Windows, one PowerShell `Get-NetAdapter` call gives the
adapters, addresses and traffic. **Public IP and location**: ipify, then ipwho.is, then ipinfo.io / ipapi.co.

## How it works
- **macOS app**: SwiftUI, compiled with `swiftc` (no Xcode project). The connection engine is
  [`mac/vpnctl`](mac/vpnctl), a bash script bundled inside the app:
  `vpnctl status|up|down 'id|type|key=value…'` and `vpnctl install <type>`.
  Connections that predate the engine (no `connect` block) still use `~/.local/bin/vpn up|down <id>` if it is
  installed; both statuses are merged.
- **Windows app**: [Tauri 2](https://tauri.app) (Rust) with a plain HTML/JS UI that matches the macOS app.
  Jobs run in a ConPTY so prompts reach the app.
  - **VPN Hub Helper** is a Windows service installed by the setup program (same exe, `--helper-service`).
    It runs as SYSTEM so VPN Hub can start WireGuard and OpenConnect tunnels without a UAC prompt each time.
  - It listens on the named pipe `\\.\pipe\vpnhub-helper`, which only signed-in users can reach.
  - It accepts a fixed list of operations (OpenConnect, WireGuard up/down, answer a prompt, stop, status),
    and every host, URL and name is validated first.
- **Shared**: [`shared/templates.json`](shared/templates.json) describes the six types (fields, detection
  paths, how to install) for both apps; [`shared/landmask.txt`](shared/landmask.txt) is the world map.

## Requirements
- **macOS** 14 (Sonoma) or newer. To build: Xcode command line tools (`swiftc`, `sips`, `iconutil`, `codesign`).
- **Windows** 10 or 11 (x64). The installer needs admin rights once (it installs the helper service).
  To build: Rust (stable), Node.js 20, and the Visual Studio C++ build tools.

## Build and run

### macOS
```bash
./build.sh
```
Compiles the Swift sources in `mac/` (main, model, store, live, runner, map, landmask, probes, extras, setup),
generates the icon with `mac/icon.swift`, and creates `~/Applications/VPN Hub.app`
(bundle id `com.rohalabs.vpnhub`, URL scheme `vpnhub://`). It signs with a local code-signing identity named
"TermDeck Local" if present, otherwise ad hoc.

```bash
./build.sh --dist
```
Builds a copy to hand out in `dist/VPN Hub.app` with no connections inside.

```bash
mac/package.sh
```
Makes `dist/VPN-Hub-<version>-mac.dmg` from the `--dist` build.

### Windows
```bash
cd windows && npm ci && npx tauri build --bundles nsis
```
Produces `windows/src-tauri/target/release/bundle/nsis/VPN Hub_<version>_x64-setup.exe`.
`npx tauri dev` runs it with live reload.

The UI can be previewed on any OS without Windows: serve the repo root
(`python3 -m http.server 5180`) and open `http://127.0.0.1:5180/windows/dev/`. That page fakes the Rust side
with sample connections (`#fresh` starts with none, to try the setup window).

To type-check the Windows code from a Mac:
```bash
cd windows/src-tauri && VPNHUB_TYPECHECK=1 cargo check --target x86_64-pc-windows-msvc
```

## Releasing
1. Bump [`VERSION`](VERSION), `windows/package.json` and `windows/src-tauri/tauri.conf.json`.
2. Publish a GitHub release tagged `v<version>` (`gh release create v3.1.0 --notes-file notes.md`).
3. Publishing the release starts [`.github/workflows/release.yml`](.github/workflows/release.yml). It builds the
   universal Mac DMG (macOS runner, `UNIVERSAL=1 mac/package.sh`, ad-hoc signed) and the Windows installer, and
   attaches both with their `.sha256` files to the release. It only runs on releases (or by hand from the
   Actions tab), not on every push.

### First open (unsigned builds)
The builds are not signed yet.
- **macOS**: right-click VPN Hub, then Open, then Open (or System Settings → Privacy & Security → Open Anyway).
  You only do this once.
- **Windows**: SmartScreen shows "Windows protected your PC". Click *More info*, then *Run anyway*.

## Data
Connection details live in `vpns.json`, edited in the app:
- macOS: `~/Library/Application Support/VPN Hub/`
- Windows: `%APPDATA%\VPN Hub\`

The same folder holds `history.json`, `prefs.json`, `status.json` and `logs/`.
Set `VPNHUB_DATA_DIR` to use another folder (handy for testing).

**Upgrading from a build with an older bundle id**: the app's settings (notification choices, remembered
prompt answers) are stored under the bundle id, now `com.rohalabs.vpnhub`. Copy them over once and move the
open-at-login item, then reopen VPN Hub:
```bash
defaults export <old-bundle-id> - | defaults import com.rohalabs.vpnhub -
rm -f ~/Library/LaunchAgents/<old-bundle-id>.login.plist   # then turn "Open at login" back on in Settings
```
Connections, history and logs live in the folder above and need nothing.

- Handed-out builds start empty: users add their own connections in the setup window or import a `.vpnhub` profile.
- Your own Mac build is seeded on first run:
  - from `vpns.private.json` at the repo root if present (gitignored);
  - otherwise from [`shared/vpns.example.json`](shared/vpns.example.json), a sanitized example with documentation IPs and example.com hosts.
- A connection can set `"tunnelIP": "10.8.0."` (the start of its tunnel address) so VPN Hub always matches that
  interface to it; useful when you run WireGuard and OpenConnect at the same time.
- Never put passwords in these files. Say where they are kept instead (e.g. "Keychain: acme-vpn").

## Project layout
```
mac/          SwiftUI app: main (app + UI), model, store (persistence, login item, engine routing),
              live (status/routes), runner (connection runner), map + landmask, probes, extras (editor),
              setup (setup window), icon (icon generator), vpnctl (engine), build.sh, package.sh
windows/      Tauri app: src-tauri/src (main, engine, helper service, jobs, store), ui/ (HTML/CSS/JS),
              dev/ (browser preview with fake data), nsis-hooks.nsh (helper service install)
shared/       templates.json (VPN types), landmask.txt (map), vpns.example.json (sample data)
docs/         screenshots
```
Gitignored local files: `vpns.private.json`, `inv-clean.json`, `moba_sessions.py*`, `*.bak`, `backup-v1/`,
`legacy/`, `dist/`, Windows build output.

## Status
v3.1.0.
- The macOS app is in daily use.
- The Windows app compiles and its UI has been checked in the browser preview; the release workflow builds the installer, but it has not yet been tried much on real Windows machines. Bug reports are welcome.
- There are no automated tests.

## License
[MIT](LICENSE).
