# Wemo Manager

A free, open-source Mac app for Wemo smart switches, dimmers and plugs, made
after Belkin shut down the Wemo app and cloud on January 31, 2026.

- **Find** every Wemo on your Wi-Fi.
- **Recover HomeKit setup codes** by reading them directly from each device,
  then **add devices to Apple Home** by scanning a QR code with your iPhone.
- **Set up factory-reset Wemos** on your Wi-Fi without Belkin's app.
- **Control** on/off and dimmer brightness, and **Identify** (blink) a switch.
- **Back up** codes with encrypted automatic backups and a printable sheet.

It's **local only**: no internet, no accounts, no analytics. It talks only to
devices on your own network.

> Not affiliated with, endorsed by, or sponsored by Belkin. "Wemo" is a
> trademark of Belkin International, used here only to say which devices this
> works with.

## Requirements

macOS 15 (Sequoia) or newer, on Apple Silicon or an Intel Mac from about 2018
onward. Codes can be read only from Wemo models with HomeKit built in.

## Install

Download the DMG from the releases page, open it, and drag Wemo Manager into
Applications. Release builds aren't signed with an Apple Developer ID, so the
first time you open the app macOS will say it can't verify it. Go to
**System Settings › Privacy & Security** and click **Open Anyway**.

## Build from source

Requires Xcode (Swift 6).

```bash
cd mac
swift test                              # run the tests
scripts/build-app.sh --dmg --install    # universal app + DMG, installed to /Applications
```

A build you make yourself opens without the "can't verify" warning. Optional:
`scripts/make-signing-cert.sh` creates a private signing certificate in your
login keychain. With it, macOS remembers the app's Local Network permission
across rebuilds.

The full user guide is in [`mac/README.md`](mac/README.md).

## Project layout

- `mac/`: the Mac app (Swift)
  - `Sources/WemoKit`: the engine: discovery (SSDP), device protocol (SOAP),
    HomeKit code reading and checking, saved list, backups, Wi-Fi setup
  - `Sources/WemoManagerApp`: the SwiftUI app
  - `Sources/wemoctl`: a command-line tool for testing
  - `Tests`: tests against mock devices. All IDs in the fixtures are fake.
- `wemo_manager/`, `tests/`: the original Python prototype (uses pywemo), kept
  for reference

## How it works

Wemo devices with built-in HomeKit store their setup code and answer a local,
read-only `GetHKSetupInfo` request. Wemo Manager checks every code it reads
against the device's own HomeKit setup payload before saving it. It confirms
Apple Home pairing by listening to the HomeKit (`_hap._tcp`) announcements
devices make on the network. It never resets, unpairs or changes a device
unless you click to do so.

## Credits and license

MIT licensed. See [LICENSE](LICENSE).

The device protocol and Wi-Fi setup are ported from
[pywemo](https://github.com/pywemo/pywemo) (MIT), which includes code from
[ouimeaux](https://github.com/iancmcc/ouimeaux) (BSD 3-Clause). See
[THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md).
