# MWB Client for macOS

A native macOS client that connects your Mac to a Windows machine running [Mouse Without Borders](https://learn.microsoft.com/en-us/windows/powertoys/mouse-without-borders) (part of Microsoft PowerToys). Share a single mouse and keyboard across both machines over your local network.

EdgeNeko maintains this fork of [Somiona's original MWB Client for macOS](https://github.com/Somiona/mwb-client-macos).

> **Disclaimer:** This project is independent and is not affiliated with or endorsed by Microsoft. It interoperates with the PowerToys Mouse Without Borders protocol by studying the published open-source implementation at [microsoft/PowerToys](https://github.com/microsoft/PowerToys).

---

## Status

Contributions and bug reports are welcome. See [Known Issues](#known-issues) for current limitations, or [open an issue](https://github.com/hv0905/mwb-client-macos/issues/new).

## Installation

Download `MWBClient.dmg` from [GitHub Releases](https://github.com/hv0905/mwb-client-macos/releases). Open the disk image and drag **MWBClient** into **Applications**. The app supports Apple silicon and Intel Macs running macOS 14 (Sonoma) or later.

---

## Features

- **Encrypted communication** — AES-256-CBC encryption on all packets with per-connection random salt + IV negotiation and PBKDF2 key derivation (100,000 iterations, PowerToys ≥ v0.101.2211 required)
- **Full MWB protocol handshake** — 10-round challenge/response with noise exchange and identity verification
- **Bi-directional input sharing** — Share your mouse and keyboard in both directions between macOS and Windows
- **Edge crossing** — Move your cursor off the edge of one screen and it appears on the other, with configurable screen position and debounce
- **Clipboard synchronization** — Sync text and images across machines via a dedicated encrypted TCP channel
- **Automatic reconnection** — Recovers from network interruptions with automatic reconnect
- **Menu bar app** — Lives in your system tray with a minimal footprint; no dock icon clutter
- **macOS native** — Built entirely in SwiftUI and Swift with strict concurrency, zero external dependencies

---

## Project Structure

```
MWBClient/
├── App/                    # Entry point, AppDelegate, Info.plist
├── Coordinator/            # Central orchestrator (AppCoordinator)
├── Network/                # TCP client, server listener, heartbeat
├── Input/                  # Event capture, injection, edge detection, key mapping
├── Clipboard/              # Clipboard sync with compression
├── Protocol/               # MWB packet format, constants, handshake
├── Crypto/                 # AES-256-CBC encryption
├── Persistence/            # UserDefaults-backed settings
├── UI/                     # Menu bar and settings
├── Utils/                  # Logger, screen info, helpers
└── Resources/              # Asset catalog
MWBClientTests/             # Unit and integration tests
```

---

## Prerequisites

- **macOS 14.0** (Sonoma) or later
- **Xcode 16.0** or later
- **Swift 6.0**
- **[XcodeGen](https://github.com/yonaskolb/XcodeGen)** — for generating the Xcode project from `project.yml`

Install XcodeGen with Homebrew:

```bash
brew install xcodegen
```

---

## Building

```bash
# Generate the Xcode project after cloning or changing the project structure
make generate

# Build and test
make build
make test

# Build a universal Release app and create build/MWBClient.dmg
make package

# Build and launch
make run
```

Or open `MWBClient.xcodeproj` in Xcode directly and hit Cmd+R.

### Releasing

GitHub Actions runs the tests and uploads a DMG artifact on pull requests and pushes to `main`. Pushing a `vMAJOR.MINOR.PATCH` tag runs the same checks and publishes the DMG to GitHub Releases when the tag matches the app version.

To publish `v1.2.0`, tag the release commit on `main` after CI passes.

```bash
git tag -a v1.2.0 -m "Release v1.2.0"
git push origin v1.2.0
```

For future releases, run `./bump_version.sh 1.2.1` on an up-to-date `main` to update the app version and build number, run the tests, and create a local commit and tag. Push the version commit, then push its tag once CI passes.

---

## Usage

### First Launch

The release app uses ad hoc signing. If macOS blocks it when you first open it from **Applications**, go to **System Settings → Privacy & Security**, click **Open Anyway** for MWBClient, and confirm.

After the app launches:

1. Go to the **Connection** page and enter your Windows machine's IP address and the security key from PowerToys.
2. Choose your screen position on the **Layout** page (this tells the app where your Windows machine sits relative to your Mac).
3. Grant **Accessibility** permissions when prompted (required for input capture and injection). You can check the status on the **Permissions** settings page.

### Connecting

- Click the menu bar icon and select **Connect**, or enable **Auto-connect on launch** in Connection settings.
- Once connected, move your cursor to the configured screen edge to cross over to the Windows machine.
- Move the cursor back to the Mac's screen edge to return.

### Clipboard Sync

Enable or disable text and image clipboard sync on the **Clipboard** settings page. Text and images up to 1 MB use the encrypted input connection; larger payloads and files use a separate encrypted TCP connection. Clipboard listeners recover automatically after transient failures, and interrupted transfers release their connections on sleep or timeout.

---

## Setting Up PowerToys (Windows Side)

1. Install [Microsoft PowerToys](https://github.com/microsoft/PowerToys) on your Windows machine.
2. Open PowerToys Settings and enable **Mouse Without Borders**.
3. On the **Mouse Without Borders** page, note the **Security Key** — you will need this on the Mac side.

---

## Known Issues

- **Drag & Drop** -- Experimental support for cross-border file dragging. This may not work flawlessly with all Windows configurations or high-integrity (Admin) applications.
- **Cursor position on cross-back** -- When the cursor returns from a remote machine to the Mac, it may appear at the position where it originally left the Mac screen instead of the expected landing position based on the remote cursor's location. *(help wanted)*
- **Layout changes during crossing** -- If the device arrangement is changed on Windows (e.g., reordering machines) while the cursor is actively controlling a remote machine from macOS, the warp-back may fail. Clicking "Refresh connection" in the Windows PowerToys Mouse Without Borders settings resolves this. *(help wanted)*
- **Multi-machine setups** -- Setups with more than 2 machines (Mac + 2+ Windows) have not been tested. The protocol support is implemented but real-world verification is needed. *(help wanted)*

---

## License

MWB Client is available under the [MIT License](LICENSE). Copyright © 2026 Somiona.
