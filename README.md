# MacQuadra 

MacQuadra is an iOS-focused fork of Basilisk II, tuned for running classic Macintosh software on iPhone and iPad. It also has a native Mac app. Both apps contain two emulator cores: Motorola 68k (Basilisk II) and PowerPC (SheepShaver).

The repository still contains the original Basilisk II source tree, but the active work in this fork is the app project in:
```text
BasiliskII/src/iOS
```
My goal is to create a tailored version which is totally customized for my personal and private use. Nevertheless, I think most – if not all – of the changes **benefit everyone**.

Code changes are made fully by AI.

## What this fork adds

- **Switch between a 68k and a PowerPC Macintosh** in the settings; both use the same disk images
- **Play sound at startup decoded from ROM file**
- Automatic emulator boot once a ROM and boot disk are available in the file system
- Optional private ZIP download URLs for a ROM file and disk image with on-the-fly inflate
- **Snaptshot:** Before a disk image is used for the first time, a copy is made automatically to preserve its initial state. Drive settings include a restore option. Copies are made strictly using APFS copy-on-write to minimize/nullify storage footprint.
- **Choose any folder** for File Sharing with iOS
- Calculate correct volume info for File Sharing (shown as used / free space in the emulated Finder)
- **Copy and paste text** between the emulated Mac and iOS or macOS, without additional software in Mac OS
- Improved interactive custom screen sizing with different preset-options
- **Dynamic screen sizes that are re-calculated on emulator start**
- Improved interactive screen size editor with calculated presets and manual input
- Mac OS reboots trigger an emulator shutdown and cold start
- **Enforced Display Settings (screen size / color depth)** While Mac OS still can change screen size and resolution, emulator settings are restored on every reboot.
- **Zoom and pinch to enlarge and move the view**
- Respects device safe screen area when needed
- **New keyboard reveal/hide gestures** that don't interfere with the zoom gestures (from side edges with one finger or pencil)
- Better pencil handling to easily double click while keeping precision
- Higher max. RAM size (512 MB)
- On-screen keyboard for German
- German localization
- Version and build information exposed in the iOS Settings app
- App Icon for Light and Dark
- New default settings

### 68k and PowerPC

Choose the *Emulator Core* under *Memory & Misc* in the settings. The change applies at the next start, also after *Restart* in the Finder. 68k is the default.

- Each core has its own ROM file. The PowerPC core is tested with System 7.6.1 and a Power Macintosh ROM with the checksum `96CD923D`.
- Both cores share the RAM size, volumes, display and sound settings. Mac model and CPU type apply only to 68k, as does the UDP tunnel.
- The PowerPC core is an interpreter without a JIT compiler.
- The PowerPC core needs Open Transport in Mac OS for network access.

The PowerPC core is in `BasiliskII/src/ppc`, its connection to the apps in `BasiliskII/src/iOS/PPC`. The target `ppc_core` builds it as a static library that exports only its interface (`B2EmulatorCore.h`), because both cores use the same names for many functions.

### Clipboard

Copy and paste text as usual, with the keys or the *Edit* menu.

- Text that is copied in Mac OS is on the clipboard of iOS or macOS immediately.
- The other way, Mac OS gets the text when you paste or switch to another program. The system may ask whether MacQuadra may read the clipboard.
- Only text is exchanged, without fonts and styles. Characters that Mac OS Roman does not have are replaced. Pictures and other contents copied in Mac OS stay there.
- Many programs, such as the Note Pad, cannot paste more than about 32,000 characters at once.
- Programs that manage a clipboard of their own may need a switch to another program and back.

### Mac app

The `MacQuadra Mac` target is a native AppKit app that shares the emulator cores and most of the platform code with the iOS app.

- **All keyboard input goes to the emulated Mac**, including shortcuts such as Command-Q, Command-W, Command-H or Command-M. To quit, choose *Shut Down* in Mac OS or *Quit MacQuadra* in the menu bar.
- Combinations of the Fn/Globe key and a letter or digit stay with macOS, for example Fn-F for full screen. Fn-Comma opens the settings.
- In full screen mode, the menu bar, title bar and Dock never appear by themselves. **Hold down Fn** and move the mouse to the top of the screen to reach the menus. On keyboards without Fn, hold down Control-Option-Command instead, also for the shortcuts with F and Comma.
- The mouse is captured in full screen mode: Mac OS receives its movements, as games expect, and it cannot reach the edges of the screen or another display. Holding down Fn releases it. Turn this off with *Emulator > Capture Mouse in Full Screen* to use the pointer speed of macOS.
- Shortcuts that macOS handles itself (Command-Tab, Command-Space, …) can be forwarded too: turn on *Emulator > Send macOS Shortcuts to Mac OS* and allow MacQuadra to override system protections under *Privacy & Security > System & App Protection Override* (macOS 27.3 or later; the app opens this page for you). A dash instead of a check mark in the menu means that the permission is still missing.
- With the resolution *Screen*, the default, Mac OS uses the size of the window at every start, or the whole screen in full screen mode. *Pixel Magnification* (1×, 2×, 4×) enlarges its pixels. Window size and full screen mode are kept when you quit.
- Drag disk images from the Finder into the lists in the settings, and drag them within the lists to change the order in which Mac OS mounts them.
- ROM file, disk images, snapshots and the default File Sharing folder are kept in `~/Library/Application Support/MacQuadra`.

## Legal note

This repository does not include or link to a Macintosh ROM, Mac OS, or any Apple system software.

To use the emulator you need your own legally obtained Macintosh ROM image and a compatible classic Mac OS installation or disk image. Do not publish ROMs, system disks, or private download URLs in this repository.

## Requirements

- macOS with Xcode
- An Apple development team for device builds
- iOS/iPadOS 27 or later for the iOS app, macOS 27 or later for the Mac app
- A compatible 68k Macintosh ROM file, usually `.rom`, and a Power Macintosh ROM file for the PowerPC core
- A bootable classic Mac OS disk image, for example `.img`, `.dsk`, `.hd`, or `.disk`

## Building

Open the iOS project in Xcode:

```sh
open BasiliskII/src/iOS/MacQuadra.xcodeproj
```

Then select the `MacQuadra iOS` scheme and build for an iPhone or iPad device.

You will probably need to change the signing team and bundle identifier before installing the app on your own device.

For the Mac app, select the `MacQuadra Mac` scheme. It is signed to run locally and needs no development team.

### Version and build number

Both files are at the top of the project navigator and apply to all targets:

- `Config/Version.xcconfig` contains the marketing version (`MARKETING_VERSION`). Change it only there, not in a target's *General* tab.
- `Config/BuildNumber.xcconfig` contains the build number `yyyyMMdd.HHmmss`. A build pre-action of the schemes (`Scripts/bump_build_number.sh`) writes a new one before every build. The file is ignored by git.

To keep the number for the next build, for example to give the Mac app the same one as the iOS app, set `KEEP_BUILD_NUMBER = YES` in `BuildNumber.xcconfig`. It resets itself to `NO` after that build. New schemes need the same pre-action.

## Configure private download for supplying ROM and disk image
For personal builds or private TestFlight distribution, you can configure private ZIP download URLs.
This provides a **Zero-Click Setup process:** Install the app – and it will boot up from scratch.

Copy the example file:

```sh
cp BasiliskII/src/iOS/BasiliskII/B2PrivateResourceURLs.example.h \
   BasiliskII/src/iOS/BasiliskII/B2PrivateResourceURLs.h
```

Then edit `B2PrivateResourceURLs.h`:

```objc
#define B2_PRIVATE_ROM_ZIP_URL_68K @"https://example.com/private/quadra-rom.zip"
#define B2_PRIVATE_ROM_ZIP_URL_PPC @"https://example.com/private/powermac-rom.zip"
#define B2_PRIVATE_DISK_ZIP_URL @"https://example.com/private/system-disk.zip"
```

`B2PrivateResourceURLs.h` is ignored by git and must stay private.

Both ROMs and the disk image are downloaded at the first launch, so the app works offline afterwards. Leave the URL of the PowerPC ROM `nil` if you do not need the PowerPC core.

Each ZIP archive must contain exactly one file: one ROM file or one disk image. ZIP archives with multiple files, folders, or encrypted entries are not supported. The ZIP file is inflated on-the-fly while being downloaded. **When the download finishes, the file is ready to use!**

## Repository background

Basilisk II is an open source 68k Macintosh emulator originally written by Christian Bauer and contributors. SheepShaver, by the same author and contributors, is its PowerPC counterpart. This fork uses its emulator core; the rest of the SheepShaver source tree was removed and is still available in the Git history.

This fork keeps that history but focuses on a practical iOS app experience.

## License

Basilisk II and SheepShaver are distributed under the GNU General Public License. See the license files in the original source tree for details.
