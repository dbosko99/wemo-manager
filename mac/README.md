# Wemo Manager

A Mac app for your Wemo light switches, dimmers and plugs. It works only on
your home network, with no cloud, no accounts and no analytics. Belkin shut
down its Wemo app and servers on January 31, 2026. This app gives you back
what matters:

- **Find** every Wemo on your Wi-Fi.
- **Keep each device's HomeKit code.** The app reads the code straight from
  the device and saves it on this Mac.
- **Add devices to Apple Home** by scanning a QR code with your iPhone. The
  app confirms when a device has been added.
- **Control** each device: on/off, brightness, and **Identify** (a quick
  blink that shows which switch is which).
- **Set up a factory-reset Wemo** on your Wi-Fi without Belkin's app.
- **Back up** your codes: an encrypted file, plus a printable sheet.

---

## Installing

It runs on any Mac with **macOS 15 (Sequoia) or newer**: Apple Silicon, or Intel
from about 2018 onward.

1. Open `dist/Wemo Manager 1.2.1.dmg` (in this folder).
2. Drag **Wemo Manager** onto the **Applications** folder in that window.
3. Eject the disk image. Keep the `.dmg` somewhere safe as a spare copy.
4. Open Wemo Manager from Applications or Launchpad.

The first time you open it, macOS asks to let the app **find devices on your
local network**. Click **Allow**, because the app can't see your Wemos
without it. If you clicked Don't Allow, go to **System Settings › Privacy &
Security › Local Network** and turn on Wemo Manager.

To update after a code change, run this in Terminal:

```bash
cd ~/Developer/wemo-app/mac && scripts/build-app.sh --dmg --install
```

This replaces the copy in Applications. Your saved devices and codes are
never touched.

---

## Everyday use

| To… | Do this |
|---|---|
| Find devices | Click **↻** in the toolbar (or press ⌘R). This also runs at launch. |
| See a device | Click it in the sidebar. |
| Turn on/off | Click the big round button. The app shows the state the device actually reports. |
| Dim | Drag the brightness slider. The change is sent when you let go. |
| Find which switch is which | Click **Identify**. It blinks twice, then goes back to how it was. |
| See the HomeKit code | Click **Show**. It hides itself again after 30 seconds. |
| Add to Apple Home | Click **Add to Apple Home…** and scan the QR code with your iPhone's Home app. |
| Name a device or give it a room | Edit **Name & Room**, then click **Save**. |
| Set up a reset Wemo | Click **+** (⌘N). See below. |

### Setting up a factory-reset Wemo

1. Factory-reset the Wemo using the steps in its manual. Its light blinks and
   it creates a Wi-Fi network named like `Wemo.Mini.123`.
2. In the app, click **+** and then **Start**.
3. Click **Switch to the Wemo Network for Me**. The first time, macOS asks for
   Location access; it needs that only to show Wi-Fi network names. Or join
   the `Wemo.` network yourself from the Wi-Fi menu. The Mac is offline for a
   minute, which is expected.
4. The app finds the Wemo and **saves its HomeKit code right away**.
5. Choose your home Wi-Fi, type its password, and click **Connect**.
6. The Mac switches back to your Wi-Fi and the app looks for the Wemo there.
   Then click **Add to Apple Home…**.

Tips:
- Wemo joins only **2.4 GHz** Wi-Fi with **WPA2** security. If your router is
  WPA3-only, switch it to "WPA2/WPA3" mode.
- If setup says it "lost the device", it usually worked anyway. The Wemo
  leaves its setup network the moment it joins yours.

---

## Keeping your codes safe

Go to **Backup & Export** in the sidebar.

- **Automatic Backups** (recommended): turn this on once with a backup
  password and a folder. iCloud Drive is suggested, so a copy survives if the
  Mac is lost. After that, an encrypted backup is saved whenever a device is
  added or removed, a HomeKit code is saved, or you rename a device or change
  its room. Turning lights on and off doesn't trigger a backup. The newest 10
  are kept. The password is never saved, only a key made from it, kept in the
  app's private data folder. Restoring needs the password.
- **Encrypted Backup**: a one-off export, a file protected by a password you
  choose. It's safe to keep in iCloud Drive or on a USB stick. If you forget
  the password, the file can't be opened.
- **Printable Code Sheet**: plain paper for your house documents. Anyone who
  sees it can read the codes, so store it like a spare key.
- **Restore**: before anything is replaced, the app shows exactly what would
  change.

Your data lives in the `WemoManager` folder in your home folder:

| File | What it is |
|---|---|
| `registry.json` | Your saved devices and codes. Only your Mac account can read it. |
| `registry.json.bak` | The previous version, kept automatically. |
| `activity.log` | What the app did and when. It never contains codes or passwords. |
| `auto-backup.json` | Automatic backup settings (only if turned on). Holds the backup key, never the password. |

---

## What the app never does

- It never resets or unpairs a device, or removes it from Apple Home.
- It never switches a device on or off unless you click.
- It never stores, logs or sends your Wi-Fi password anywhere except to the
  Wemo during setup.
- It never uses the internet. It talks only to devices on your own network.
- It never overwrites a saved code or deletes a device without asking first.

---

## Troubleshooting

- **A device isn't found.** Check that it has power and is on Wi-Fi, and that
  this Mac is on the same network (not a guest network). Turn off "AP
  isolation" or "client isolation" in your router if it's on.
- **All devices say "Not responding" right after an update.** macOS is asking
  again for Local Network access. Allow it, then click ↻.
- **No HomeKit code.** Older Wemo models don't have HomeKit built in. Use a
  bridge such as Home Assistant or Homebridge instead.
- **"Couldn't switch back automatically."** Choose your network from the Wi-Fi
  menu yourself. Nothing is lost.

---

## For tinkering (optional)

You don't need any of this to use the app.

```bash
cd ~/Developer/wemo-app/mac
swift test                                   # run the automated tests
scripts/build-app.sh --dmg --install         # rebuild the app + disk image
swift build -c release --product wemoctl
.build/release/wemoctl scan --codes          # command-line scan
.build/release/wemoctl list | where | home   # list devices, data folder, Apple Home status
```

Builds are signed with a private certificate named "Wemo Manager Local Signing"
in your login keychain, created once by `scripts/make-signing-cert.sh`. Because
every build uses the same certificate, macOS remembers the app's Local Network
and Location permissions across rebuilds. If the certificate is ever deleted,
run that script again and allow the permissions one more time.

To rename the app, change `Brand.appName` in
`Sources/WemoManagerApp/Brand.swift` and `APP_NAME` in `scripts/build-app.sh`.
To change the icon, replace `Resources/AppIcon-1024.png`. Then rebuild.

Where the code lives:
- `Sources/WemoKit`: the engine (discovery, device protocol, HomeKit codes,
  saved list, backups, Wi-Fi setup).
- `Sources/WemoManagerApp`: the app's screens.
- `Sources/wemoctl`: the command-line tool.
- `Tests`: automated tests against mock devices.

The device protocol is ported from the open-source pywemo library and checked
against real devices. The older Python version in `~/Developer/wemo-app` uses
the same data files and is kept only for reference.
