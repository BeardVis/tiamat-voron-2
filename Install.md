# Installation

Step-by-step instructions for provisioning a fresh Tiamat host, from a blank
SD card to a running Klipper/Moonraker/Mainsail stack with the Cartographer
plugin installed. For hardware details and the software stack overview, see
the main [README](README.md).

`scripts/install-tiamat.sh` does the host provisioning and links this repo's
[`config/`](config) directory straight into `~/printer_data/config` — config
changes on the printer *are* changes to this repo.

## What you'll need

- A MicroSD card and a way to flash it
- A monitor (HDMI-to-Micro-HDMI) and USB keyboard, for first boot only
- Network access — WiFi credentials, or an ethernet cable

## 1. Flash Armbian to the SD card

Use the [Armbian Imager](https://blog.armbian.com/meet-our-new-armbian-imager-2-0/):

1. Board: **BigTreeTech CB1**
2. OS image — tested against **Armbian 26.2.1 Minimal (Debian 13)**
3. Select the target storage device and flash

Insert the card into the Manta M8P and power it on. First boot takes 1–2 minutes.

## 2. First boot setup

1. Connect the display and keyboard.
2. Set a root password and create your local user when prompted.
3. When asked to connect over wireless, choose **No** — WiFi is configured
   in the next step (the first-boot wizard's wireless setup is unreliable on
   this board).
4. Configure timezone and location as prompted.

## 3. Configure networking

Skip this step if you're using ethernet.

```sh
armbian-config
```

`Network` → `BNS001 - Basic network setup` → `wlan0`, then follow the
prompts for your SSID and password. Exit, and verify:

```sh
ping -4 google.com
```

> **Note:** the CB1's onboard RTL8189 WiFi driver occasionally doesn't
> enumerate `wlan0` immediately after boot. If it's missing from the
> network list, wait a few seconds and reopen the menu, or reboot once more.

Reboot and log back in with your local user:

```sh
sudo reboot
```

## 4. Clone this repository

```sh
sudo apt update && sudo apt install git -y
cd ~
git clone https://github.com/BeardVis/tiamat-voron-2.git
```

## 5. Run the install script — pass 1

Run **without `sudo`** — the script escalates internally only where it needs to.

```sh
./tiamat-voron-2/scripts/install-tiamat.sh --hostname tiamat
```

This sets the hostname, brings up `can0`, installs base dependencies, clones
KIAUH, and then stops with instructions for the next step — Klipper/Moonraker/Mainsail
installation is interactive and isn't driven by this script.

## 6. Install Klipper, Moonraker, and Mainsail via KIAUH

```sh
~/kiauh/kiauh.sh
```

Install, in order:

1. **Klipper** — 1 instance
2. **Moonraker**
3. **Mainsail** — confirm the prompt to download the recommended Mainsail config
4. **Klipper TMC Autotune** extension

Exit KIAUH once all four are installed.

## 7. Run the install script — pass 2

```sh
./tiamat-voron-2/scripts/install-tiamat.sh
```

This pass detects Klipper is installed and continues automatically: it
archives any stray KIAUH-generated config files (`moonraker.secrets` and
`mainsail.cfg` are preserved, everything else goes to a timestamped backup —
nothing is deleted), symlinks [`config/`](config) into
`~/printer_data/config`, installs the `numpy` workaround the Cartographer
plugin needs, and installs the Cartographer plugin and firmware repo.

## Post-install

Two things are left for you, since they depend on your specific probe unit:

- Add `[mcu cartographer]` / `[cartographer]` / `[bed_mesh]` to
  `config/printer.cfg` with your probe's CAN UUID and offsets — see the
  [Cartographer docs](https://docs.cartographer3d.com).
- Add `[update_manager cartographer_plugin]` and
  `[update_manager Cartographer Firmware]` entries to `config/moonraker.conf`.

Commit both back to this repo once set.

For MCU firmware flashing, see [Update.md](Update.md) rather than this doc.

## Script reference

```sh
./scripts/install-tiamat.sh [options]
```

| Flag              | Description                             |
| ----------------- | ---------------------------------------- |
| `--hostname NAME` | Hostname to set (default: `tiamat`)      |
| `--status`        | Print phase completion status and exit   |
| `-h`, `--help`    | Show usage                               |

Phase completion is tracked in `~/.tiamat-setup/`, so re-running after an
interruption resumes rather than repeating work.

## Troubleshooting

**`sudo: ./scripts/install-tiamat.sh: command not found`**
The script isn't marked executable: `chmod +x scripts/install-tiamat.sh`. If
this recurs on fresh clones, fix it in the repo once with
`git update-index --chmod=+x scripts/install-tiamat.sh`.

**`Run this as your normal user (it calls sudo itself), not as root.`**
Don't prefix with `sudo` — run as your regular user and let the script
elevate only where it needs to.

**`~/klippy-env not found` / `~/klipper not found`**
Pass 2 was run before finishing step 6. Run `~/kiauh/kiauh.sh` and install
Klipper, Moonraker, and Mainsail first.