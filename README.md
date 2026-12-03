 <div align="right">
  <a href="https://github.com/rintoji/aic8800dc-linux-fix">
    <img src="github-corner-cutout.svg" width="80" alt="View source on GitHub">
  </a>
</div>

<div align="center">

<img src="AX300.png" alt="Tenda AX300" width="190">
<br><br>

# AIC8800DC Wi-Fi Driver

### Legacy MCU1 Driver · Tenda AX300 / U2

<p>
  <img src="https://img.shields.io/badge/SHELL-100%25-89e051?style=for-the-badge&logo=gnubash&logoColor=white">
  <img src="https://img.shields.io/badge/MCU-MCU1-blue?style=for-the-badge">
  <img src="https://img.shields.io/badge/PLATFORM-ARCH%20LINUX-1793d1?style=for-the-badge&logo=archlinux&logoColor=white">
  <img src="https://img.shields.io/badge/STATUS-TESTED-brightgreen?style=for-the-badge">
</p>

<p>
  <b>One script. One driver. Your Wi-Fi back.</b>
</p>

</div>

---

One-script installer for USB Wi-Fi adapters based on the **AIC8800DC** chip with **MCU revision 1**

(USB ID `2604:0014` on the Tenda AX300, also `a69c:88dc`, `a69c:8800`, …).

<sub>Tested on Arch / Omarchy Linux (kernel 7.2.x), 2026-10-29.</sub>

---

## ⚡ TL;DR

Quick commands to get started:

```bash
# Install or repair
sudo ./aic8800-legacy-install.sh

# Health check
sudo ./aic8800-legacy-install.sh --status

# Uninstall
sudo ./aic8800-legacy-install.sh --uninstall
```

Needs internet only to download the driver source (4 MB). If you have no internet on that machine, use the offline kit (see below) or tether a phone.

---

## 🔍 Why a special script?

The upstream project's `main` branch only supports **MCU0** sticks. On an **MCU1** stick it dies during firmware upload:

```
Start app: 00130009, 4
start app fail: -110
aic8800_fdrv 1-7:1.0: probe with driver aic8800_fdrv failed with error -1
```

…and you get no `wlan0` at all.

The fix is upstream's **`legacy-mcu1`** profile, which pairs the old firmware
with the matching loader. This script installs it from a **pinned commit**
(`5a63ce8fe0548e740af55715ff575159227acfef`) so it never silently changes.

With it, the kernel log shows:

```
issue71: checking legacy V3 DPD result
issue71: legacy V3 DPD flash result is valid
Start app: 00150000, 5
Firmware Version: zh Aug 08 2022 14:54:51 - gcf79227
New interface create wlan0
```

---

## What the script changes

| Path | Purpose |
|---|---|
| `/usr/src/aic8800-1.0.0/` | DKMS source (legacy-mcu1) |
| `/lib/firmware/aic8800*/` | matched firmware (md5-verified) |
| `/etc/modules-load.d/aic8800.conf` | load driver at boot |
| `/etc/modprobe.d/aic8800.conf` | correct load order (`aic_load_fw` first) |
| `/etc/udev/rules.d/99-aic8800.rules` | switch the stick out of USB-storage mode |
| `/etc/NetworkManager/conf.d/99-aic-wifi.conf` | **disable MAC randomization** |
| `/etc/pacman.conf` | adds `aic8800d80-dkms` to `IgnorePkg` |
| `/var/log/aic8800-install.log` | full log of the last run |

It is **idempotent** and safe to re-run. It backs up the previously installed
kernel modules to `/var/backup/aic8800-<timestamp>/` and restores them if a
build fails.

### Why MAC randomization is disabled

This chip's firmware does not follow MAC address changes. NetworkManager
randomizes the MAC for scanning by default, so `wpa_supplicant` computes the
WPA handshake for one MAC while the chip answers with another. The AP then
rejects the handshake and NetworkManager reports **"wrong password"** even
when the password is correct. Pinning the permanent MAC fixes it.

---

## Usage

### Install / repair

```bash
chmod +x aic8800-legacy-install.sh
sudo ./aic8800-legacy-install.sh
```

Then connect:

```bash
nmcli device wifi connect "YOUR_SSID" --ask
```

or use the network icon in the top bar.

### Offline install

If the machine has no working internet:

1. Copy the kit to the machine (USB stick, phone, …).
2. Extract it and run:

```bash
tar xzf aic8800-legacy-kit.tar.gz
cd aic8800-legacy-kit
sudo ./aic8800-legacy-install.sh --src ./source --offline
```

### After a kernel update

Nothing to do — DKMS rebuilds the module automatically. Verify with:

```bash
sudo ./aic8800-legacy-install.sh --status
```

### Remove everything

```bash
sudo ./aic8800-legacy-install.sh --uninstall
```

---

## Troubleshooting

**Stick not detected at all / `lsusb` shows `a69c:5721`–`572f`**
The stick is in USB-storage (bootloader) mode. The udev rule ejects it
automatically, but it needs `eject` installed:

```bash
sudo pacman -S --needed eject
```

If it stays stuck, do a **full shutdown** (not reboot), unplug the stick for
20 seconds, plug it back in and boot. MCU1 sticks occasionally need that cold
power cycle after a failed probe.

**Wi-Fi interface exists but scanning is empty**
Re-run the installer — the udev/NM config may be missing.

**"Wrong password" with the right password**
That is the MAC randomization issue. Re-run the installer (it rewrites
`99-aic-wifi.conf`) and reconnect. Also check that your saved NetworkManager
profile has `802-11-wireless.cloned-mac-address` = `permanent`:

```bash
nmcli con show "YOUR_SSID" | grep cloned-mac
```

**Module fails to load with "Key was rejected by service"**
Secure Boot is on and the DKMS signing key is not enrolled:

```bash
sudo mokutil --import /var/lib/dkms/mok.pub
```

Then reboot and follow the MOK enrollment screen.

**After reinstalling the OS**
Run this script again. Nothing else is needed.

**Do not install/upgrade the AUR package `aic8800d80-dkms`**
It tracks the broken `main` branch. The script pins it via `IgnorePkg`, but if
you ever force-reinstall it, run this script again afterwards.

---

## Requirements

- Arch / Omarchy (any distro with `dkms` works, paths are standard)
- `dkms`, `base-devel` (gcc, make)
- kernel headers for **every** installed kernel
  (`linux-headers`, `linux-omarchy-headers`, …)
- `eject` for the USB mode switch
- NetworkManager (the MAC-randomization fix is NM-specific)

## Source

Upstream: <https://github.com/shenmintao/aic8800d80> — branch `legacy-mcu1`,
pinned commit `5a63ce8fe0548e740af55715ff575159227acfef` (2026-10-28).
Issue #71 documents the MCU1 firmware-upload timeout this profile fixes.

---

## License

The driver code installed by this script is
[AIC8800 open-source driver](https://github.com/shenmintao/aic8800d80), licensed
under the **GNU General Public License v2.0** (see `LICENSE`). This installer
script is distributed under the same terms.

Nothing is redistributed here: the script downloads the pinned upstream commit
at install time. The offline kit release attaches the upstream source tree so
the same install works without internet, under the same GPL-2.0 terms.
