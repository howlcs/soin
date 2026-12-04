<h1 align="center">soin</h1>

<p align="center">
  A lightweight desktop app to browse and apply League of Legends skins.
</p>

## Features

- Browse all champions and their skins with splash art previews
- Download individual skins or batch download all skins for a champion
- Select and apply multiple skins at once - one per champion
- Choose which official skin a downloaded skin replaces
- Import custom mods (.fantome/.zip/.modpkg)
- Real-time patcher status (importing, waiting for game, skins active, etc.)
- Game auto-detection - finds your League installation automatically
- Storage management - clear downloaded skins and patcher data
- macOS native - Apple Silicon and Intel

## Usage

1. **Start League client** - Open the Riot/League client first and leave it running.
2. **Run soin** - Open the app once the client is up.
3. **Download & apply skins** - Pick a champion, download skins if needed, then go to **My Skins**, select one skin per champion, and click **Apply**.
4. **Start your game** - With the patcher showing **Waiting for game**, queue up and play.

> **Important:** Apply the skin before champion select ends (use the default skin in client) so it is locked in when the game starts. If it does not apply, close the game, reopen League, run the app again, apply, and reconnect.

## Disclaimer

This project is not endorsed by Riot Games and does not reflect the views or opinions of Riot Games or anyone officially involved in producing or managing Riot Games properties. Riot Games and all associated properties are trademarks or registered trademarks of Riot Games, Inc.

Skins are visible only to you and do not affect gameplay or provide any competitive advantage. Use at your own risk.

## Build

Needs Xcode 16 or later (Swift 5.10+) and cmake. soin runs on macOS 14 or later.

```
scripts/build.sh            # universal soin.app in build/ (Apple Silicon + Intel)
scripts/build.sh --install  # same, then replaces /Applications/soin.app
```

The interface is SwiftUI (`app/`). Skin import, overlay building and game patching are done by `mod-tools` (C++, `mod-tools/`), which ships inside the app.

## How it runs

soin runs as your user. Only the game patcher needs root: at launch, when the patcher is missing or out of date, soin asks for your password once and installs a root-owned copy of `mod-tools` in `/Library/PrivilegedHelperTools`, with a sudoers rule that allows only `runoverlay`. Downloading, unpacking and building skins never run as root.
