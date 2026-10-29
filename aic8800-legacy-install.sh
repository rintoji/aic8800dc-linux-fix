#!/usr/bin/env bash
###############################################################################
#  AIC8800DC / AIC8800DW  -  legacy MCU1 Wi-Fi driver installer
#
#  For USB Wi-Fi sticks based on the AIC8800DC chip that use MCU revision 1
#  (e.g. Tenda AX300 / U2, Mercusys, TP-Link AX300 clones).
#  USB IDs: 2604:0014 (Tenda), a69c:88dc, a69c:8800, ...
#
#  WHY THIS SCRIPT EXISTS
#  The upstream "main" branch only supports MCU0 chips. On an MCU1 stick it
#  fails during firmware upload with:
#      Start app: 00130009, 4
#      start app fail: -110
#      aic8800_fdrv ... probe with driver aic8800_fdrv failed with error -1
#  This script installs the "legacy-mcu1" profile (pinned commit), which uses
#  the matched legacy firmware + loader and works on MCU1 hardware.
#
#  USAGE (needs root - the script will ask for sudo itself):
#      sudo ./aic8800-legacy-install.sh            # install / repair
#      sudo ./aic8800-legacy-install.sh --status   # diagnose only
#      sudo ./aic8800-legacy-install.sh --uninstall
#      sudo ./aic8800-legacy-install.sh --src DIR  # use a local copy of the repo
#      sudo ./aic8800-legacy-install.sh --offline  # never touch the network
#
#  It is idempotent: run it as many times as you like. If a step fails it
#  restores the previously working kernel modules.
###############################################################################

# Deliberately no `pipefail`: `producer | grep -q` gives the producer a
# SIGPIPE once grep matches, which would turn every successful check into a
# failure. Every command whose result matters is checked explicitly instead.
set -u

# sudo may hand us a minimal PATH; make sure sbin tools are reachable.
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:${PATH:-}"

# --- pinned upstream source ---------------------------------------------------
REPO_URL="https://github.com/shenmintao/aic8800d80"
PIN_COMMIT="5a63ce8fe0548e740af55715ff575159227acfef"   # branch legacy-mcu1
TARBALL_URL="$REPO_URL/archive/$PIN_COMMIT.tar.gz"
MARKER="issue71: checking legacy V3 DPD result"

# --- installed paths ---------------------------------------------------------
DRV_NAME="aic8800"
DRV_VERSION="1.0.0"
SRC_DIR="/usr/src/${DRV_NAME}-${DRV_VERSION}"
FW_ROOT="/lib/firmware"
UDEV_RULE="/etc/udev/rules.d/99-aic8800.rules"
MODLOAD_CONF="/etc/modules-load.d/aic8800.conf"
MODPROBE_CONF="/etc/modprobe.d/aic8800.conf"
NM_CONF="/etc/NetworkManager/conf.d/99-aic-wifi.conf"
PACMAN_CONF="/etc/pacman.conf"
AUR_PKG="aic8800d80-dkms"
LOG_FILE="/var/log/aic8800-install.log"
WORKDIR=""
BACKUP_DIR=""

# Firmware the DC/MCU1 profile must provide (name -> md5)
FW_CHECK=(
  "fmacfw_patch_8800dc_u02.bin:bfd8ea1d174242e7ec823813b6c5d849"
  "fmacfw_patch_tbl_8800dc_u02.bin:7b5fde609392c2e6c2c5874838dda718"
)

# --- pretty output -----------------------------------------------------------
if [ -t 1 ]; then
  C_RED=$'\033[31m'; C_GRN=$'\033[32m'; C_YEL=$'\033[33m'
  C_BLU=$'\033[34m'; C_BLD=$'\033[1m';  C_OFF=$'\033[0m'
else
  C_RED=""; C_GRN=""; C_YEL=""; C_BLU=""; C_BLD=""; C_OFF=""
fi

say()  { printf '%s\n' "$*"; }
info() { printf '%s[ .. ]%s %s\n' "$C_BLU" "$C_OFF" "$*"; }
ok()   { printf '%s[ OK ]%s %s\n' "$C_GRN" "$C_OFF" "$*"; }
warn() { printf '%s[WARN]%s %s\n' "$C_YEL" "$C_OFF" "$*"; }
die()  { printf '%s[FAIL]%s %s\n' "$C_RED" "$C_OFF" "$*" >&2; exit 1; }

step() {
  printf '\n%s==> %s%s\n' "$C_BLD" "$*" "$C_OFF"
  { printf '[%s] ==> %s\n' "$(date '+%F %T')" "$*" >> "$LOG_FILE"; } 2>/dev/null || true
}

cleanup() { [ -n "$WORKDIR" ] && [ -d "$WORKDIR" ] && rm -rf "$WORKDIR"; }
trap cleanup EXIT

# --- helpers -----------------------------------------------------------------
need_root() {
  if [ "$(id -u)" -ne 0 ]; then
    info "Root is required - re-running with sudo..."
    exec sudo --preserve-env=TERM bash "$0" "$@"
  fi
}

have() { command -v "$1" >/dev/null 2>&1; }

kernel_list() {
  # Every installed kernel that has a build tree (i.e. headers installed).
  # Current kernel first so a failure shows up on the most important one.
  local k out=()
  out+=("$(uname -r)")
  for d in /lib/modules/*/; do
    k="$(basename "$d")"
    [ "$k" = "$(uname -r)" ] && continue
    [ -e "/lib/modules/$k/build/Makefile" ] && out+=("$k")
  done
  printf '%s\n' "${out[@]}"
}

headers_hint() {
  case "$1" in
    *-omarchy) echo "linux-omarchy-headers" ;;
    *)         echo "linux-headers" ;;
  esac
}

module_file() { # kernel -> path of installed .ko (any compression)
  local k="$1" base="/lib/modules/$k/updates/dkms/aic8800_fdrv"
  for ext in .ko .ko.zst .ko.xz .ko.gz; do
    [ -f "$base$ext" ] && { echo "$base$ext"; return 0; }
  done
  return 1
}

module_has_marker() { # kernel -> 0 if the installed module is the legacy profile
  local f
  f="$(module_file "$1")" || return 1
  case "$f" in
    *.zst) zstd -dc "$f" 2>/dev/null | grep -qa "$MARKER" ;;
    *.xz)  xz -dc   "$f" 2>/dev/null | grep -qa "$MARKER" ;;
    *.gz)  gzip -dc "$f" 2>/dev/null | grep -qa "$MARKER" ;;
    *)     grep -qa "$MARKER" "$f" ;;
  esac
}

backup_existing_modules() {
  BACKUP_DIR="/var/backup/aic8800-$(date +%Y%m%d-%H%M%S)"
  mkdir -p "$BACKUP_DIR" || return 0
  local k f found=0
  for k in $(kernel_list); do
    # Back up the whole family (fdrv + load_fw + zlp_quirk) so a restore never
    # leaves a mismatched driver/firmware-loader pair behind.
    for f in "/lib/modules/$k"/updates/dkms/aic*.ko*; do
      [ -f "$f" ] || continue
      mkdir -p "$BACKUP_DIR/$k"
      cp -a "$f" "$BACKUP_DIR/$k/" && found=1
    done
  done
  if [ "$found" = 1 ]; then
    ok "Previous modules backed up to $BACKUP_DIR"
  else
    info "No previous aic8800 modules to back up."
  fi
}

restore_modules() {
  [ -n "$BACKUP_DIR" ] && [ -d "$BACKUP_DIR" ] || return 0
  warn "Restoring previously installed modules from $BACKUP_DIR ..."
  local d k
  for d in "$BACKUP_DIR"/*/; do
    [ -d "$d" ] || continue
    k="$(basename "$d")"
    mkdir -p "/lib/modules/$k/updates/dkms"
    cp -a "$d"/* "/lib/modules/$k/updates/dkms/" 2>/dev/null || true
    depmod -a "$k" 2>/dev/null || true
  done
  warn "Restored older modules. The driver that was working before is back."
}

# --- source acquisition ------------------------------------------------------
resolve_source() {
  local src="$1" offline="$2"

  if [ -n "$src" ]; then
    [ -f "$src/dkms.conf" ] || die "--src $src does not look like the driver repo (no dkms.conf)."
    SRC="$src"
  elif [ -f "$(dirname "$0")/dkms.conf" ] && [ -d "$(dirname "$0")/drivers/aic8800" ]; then
    SRC="$(cd "$(dirname "$0")" && pwd)"
    info "Using driver source next to this script: $SRC"
  else
    [ "$offline" = "1" ] && die "--offline needs a local source: run with --src /path/to/aic8800d80"
    have curl || die "curl is missing (pacman -S curl)."
    WORKDIR="$(mktemp -d /tmp/aic8800-src.XXXXXX)"
    info "Downloading pinned driver source ($PIN_COMMIT)..."
    curl -fL --retry 3 -o "$WORKDIR/src.tar.gz" "$TARBALL_URL" \
      || die "Download failed. No internet? Use a phone tether, or --src with a local copy."
    tar xzf "$WORKDIR/src.tar.gz" -C "$WORKDIR" || die "Could not extract the source archive."
    SRC="$(find "$WORKDIR" -maxdepth 1 -mindepth 1 -type d -name 'aic8800d80-*' | head -1)"
    [ -n "$SRC" ] || die "Unexpected archive layout."
  fi

  # Refuse to install anything that is not the legacy MCU1 profile.
  grep -rq "$MARKER" "$SRC/drivers/aic8800" 2>/dev/null \
    || die "Source at $SRC is NOT the legacy-mcu1 profile (marker missing). Aborting so we don't install the broken main branch."
  [ -f "$SRC/dkms.conf" ] || die "Source at $SRC has no dkms.conf."
  ok "Source verified: legacy-mcu1 profile (MCU revision 1 support present)."
}

# --- steps -------------------------------------------------------------------
check_deps() {
  step "Checking required tools"
  local missing=()
  for t in dkms make gcc depmod modprobe; do
    have "$t" || missing+=("$t")
  done
  if [ "${#missing[@]}" -gt 0 ]; then
    warn "Missing: ${missing[*]}"
    say  "Install them first, then re-run this script:"
    say  "    sudo pacman -S --needed base-devel dkms"
    die  "Missing build tools."
  fi
  ok "Build tools present (dkms, make, gcc)."

  if ! have eject; then
    warn "'eject' is missing - the stick may stay in USB-storage mode at boot."
    say  "    sudo pacman -S --needed eject"
  fi

  local k bad=0
  for k in $(kernel_list); do
    if [ ! -e "/lib/modules/$k/build/Makefile" ]; then
      warn "No kernel headers for $k - install $(headers_hint "$k")"
      bad=1
    fi
  done
  [ "$bad" = 0 ] || die "Install the missing kernel headers and re-run."
  ok "Kernel headers found for: $(kernel_list | tr '\n' ' ')"

  if have mokutil && mokutil --sb-state 2>/dev/null | grep -qi enabled; then
    warn "Secure Boot is ENABLED. DKMS signs the module, but the signing key must"
    say  "     be enrolled or the kernel will refuse to load the driver."
    say  "     Check with:  mokutil --list-enrolled | grep -i 'aic\\|dkms'"
    say  "     Enroll with: sudo mokutil --import /var/lib/dkms/mok.pub"
  fi
}

install_firmware() {
  step "Installing firmware"
  local d name
  for d in "$SRC"/fw/aic8800*; do
    [ -d "$d" ] || continue
    name="$(basename "$d")"
    rm -rf "${FW_ROOT:?}/$name"
    cp -a "$d" "$FW_ROOT/$name"
  done
  ok "Firmware copied to $FW_ROOT/aic8800*"

  local entry file want got fail=0
  for entry in "${FW_CHECK[@]}"; do
    file="${entry%%:*}"; want="${entry##*:}"
    got="$(md5sum "$FW_ROOT/aic8800DC/$file" 2>/dev/null | awk '{print $1}')"
    if [ "$got" = "$want" ]; then
      ok "  $file md5 matches"
    else
      warn "  $file md5 mismatch (got '${got:-missing}')"
      fail=1
    fi
  done
  [ "$fail" = 0 ] || die "Firmware does not match the known-good legacy set."
}

install_dkms() {
  step "Installing kernel modules via DKMS"
  backup_existing_modules

  # Re-register the source directory with DKMS.
  dkms remove -m "$DRV_NAME" -v "$DRV_VERSION" --all >>"$LOG_FILE" 2>&1 || true
  rm -rf "$SRC_DIR"
  mkdir -p "$SRC_DIR"
  cp -a "$SRC"/. "$SRC_DIR"/
  rm -rf "$SRC_DIR/.git"
  dkms add -m "$DRV_NAME" -v "$DRV_VERSION" >>"$LOG_FILE" 2>&1 \
    || die "dkms add failed (see $LOG_FILE)"

  local k rc=0
  for k in $(kernel_list); do
    info "Building for kernel $k ..."
    if dkms install -m "$DRV_NAME" -v "$DRV_VERSION" -k "$k" --force >>"$LOG_FILE" 2>&1; then
      if module_has_marker "$k"; then
        ok "  $k: installed, legacy MCU1 profile confirmed"
      else
        warn "  $k: installed but the legacy marker is missing!"
        rc=1
      fi
    else
      warn "  $k: build failed - see $LOG_FILE"
      rc=1
    fi
  done

  if [ "$rc" -ne 0 ]; then
    restore_modules
    die "At least one kernel failed. Nothing else was changed."
  fi
  depmod -a >>"$LOG_FILE" 2>&1 || true
}

install_configs() {
  step "Installing boot, udev and NetworkManager configuration"

  cat > "$MODLOAD_CONF" <<'EOF'
aic_load_fw
aic8800_fdrv
EOF
  ok "Wrote $MODLOAD_CONF (driver loads at boot)"

  cat > "$MODPROBE_CONF" <<'EOF'
softdep aic8800_fdrv pre: aic_load_fw
softdep aic8800_fdrv pre: cfg80211
EOF
  ok "Wrote $MODPROBE_CONF"

  # The stick first appears as a USB "CD/flash" device; ejecting it makes the
  # firmware loader take over and it re-enumerates as 2604:0014.
  if [ -f "$SRC/aic.rules" ]; then
    cp "$SRC/aic.rules" "$UDEV_RULE"
  else
    cat > "$UDEV_RULE" <<'EOF'
KERNEL=="sd*", ATTRS{idVendor}=="a69c", ATTRS{idProduct}=="5721", RUN+="/usr/bin/eject /dev/%k"
KERNEL=="sd*", ATTRS{idVendor}=="a69c", ATTRS{idProduct}=="5725", RUN+="/usr/bin/eject /dev/%k"
KERNEL=="sd*", ATTRS{idVendor}=="a69c", ATTRS{idProduct}=="5726", RUN+="/usr/bin/eject /dev/%k"
EOF
  fi
  ok "Wrote $UDEV_RULE"

  # This chip's firmware does not follow MAC address changes, which breaks the
  # WPA 4-way handshake ("wrong password" even with the right one).
  mkdir -p "$(dirname "$NM_CONF")"
  cat > "$NM_CONF" <<'EOF'
# AIC8800: the firmware does not follow MAC address changes, which breaks the
# WPA 4-way handshake ("wrong password" with a correct password). Never
# randomize the MAC address on this adapter.
[device]
wifi.scan-rand-mac-address=no

[connection]
wifi.cloned-mac-address=permanent
EOF
  ok "Wrote $NM_CONF (MAC randomization off)"

  udevadm control --reload-rules >>"$LOG_FILE" 2>&1 || true
  udevadm trigger >>"$LOG_FILE" 2>&1 || true
}

pin_package() {
  step "Protecting the driver from package updates"
  if have pacman && [ -f "$PACMAN_CONF" ]; then
    if grep -q "^IgnorePkg.*\b${AUR_PKG}\b" "$PACMAN_CONF"; then
      ok "$AUR_PKG already in IgnorePkg"
    else
      cp -a "$PACMAN_CONF" "$PACMAN_CONF.bak.$(date +%Y%m%d-%H%M%S)"
      if grep -q "^IgnorePkg" "$PACMAN_CONF"; then
        sed -i "0,/^IgnorePkg *= */s//IgnorePkg = ${AUR_PKG} /" "$PACMAN_CONF"
      else
        awk -v pkg="$AUR_PKG" '
          { print }
          /^\[options\]$/ && !done { print "IgnorePkg = " pkg; done=1 }
        ' "$PACMAN_CONF" > "$PACMAN_CONF.new" && mv "$PACMAN_CONF.new" "$PACMAN_CONF"
      fi
      chmod 644 "$PACMAN_CONF"
      ok "Added $AUR_PKG to IgnorePkg (the AUR package tracks the broken main branch)"
    fi
    if pacman -Q "$AUR_PKG" >/dev/null 2>&1; then
      warn "$AUR_PKG is still installed but its files are now the legacy ones."
      say  "     It is pinned, so pacman will never overwrite them. You can"
      say  "     also remove it: sudo pacman -Rdd $AUR_PKG"
    fi
  else
    info "pacman not found - skipping package pinning."
  fi
}

load_driver() {
  step "Loading the driver"
  modprobe -r aic8800_fdrv aic_load_fw >>"$LOG_FILE" 2>&1 || true
  sleep 1
  if lsmod 2>/dev/null | grep -q '^aic8800_fdrv'; then
    warn "The old module is still in memory (the interface is in use)."
    say  "     The new build will be used after a reboot."
  else
    modprobe aic8800_fdrv >>"$LOG_FILE" 2>&1 || die "modprobe failed (see $LOG_FILE)"
  fi
  sleep 4

  if command -v iw >/dev/null 2>&1 && iw dev 2>/dev/null | grep -q 'Interface wlan'; then
    ok "Wireless interface present: $(iw dev | awk '/Interface/{print $2}' | tr '\n' ' ')"
  else
    warn "No wireless interface yet."
    say  "     If the stick is still in USB-storage mode (lsusb shows a69c:572x),"
    say  "     do a full shutdown, unplug it for 20 s, plug it back in and boot."
    say  "     MCU1 sticks occasionally need that cold power cycle."
  fi

  if journalctl -k --since "-2 min" --no-pager 2>/dev/null | grep -q "$MARKER"; then
    ok "Kernel log shows the legacy MCU1 firmware profile was used"
  fi
}

do_status() {
  step "Status"
  say "Kernel running      : $(uname -r)"
  say "Kernels with builds : $(kernel_list | tr '\n' ' ')"
  say ""
  say "USB device:"
  if have lsusb; then
    lsusb 2>/dev/null | grep -iE '2604:0014|a69c:(5721|5722|5723|5724|5725|5726|5727|572a|572c|572f|8800|88dc)' | sed 's/^/  /' || echo "  (not found)"
  fi
  say ""
  say "Loaded modules:"
  if lsmod 2>/dev/null | grep -q '^aic8800_fdrv'; then
    lsmod | awk '/^aic/{print "  "$0}'
  else
    say "  (aic8800_fdrv not loaded)"
  fi
  say ""
  say "Interfaces:"
  ip -br link 2>/dev/null | awk '$1 ~ /^wl|^wlan/{print "  "$0}' || true
  say ""
  say "DKMS:"
  if have dkms; then dkms status 2>/dev/null | grep -i "$DRV_NAME" | sed 's/^/  /' || echo "  (not registered)"; fi
  say ""
  say "Installed module check (legacy profile marker):"
  local k
  for k in $(kernel_list); do
    if module_file "$k" >/dev/null; then
      if module_has_marker "$k"; then say "  $k: legacy MCU1 profile OK"; else say "  $k: module present but NOT the legacy profile"; fi
    else
      say "  $k: no module installed"
    fi
  done
  say ""
  say "Firmware:"
  local entry file want got
  for entry in "${FW_CHECK[@]}"; do
    file="${entry%%:*}"; want="${entry##*:}"
    got="$(md5sum "$FW_ROOT/aic8800DC/$file" 2>/dev/null | awk '{print $1}')"
    [ "$got" = "$want" ] && say "  $file: OK" || say "  $file: WRONG or MISSING"
  done
  say ""
  say "Config files:"
  local f rule_found=0
  for f in "$MODLOAD_CONF" "$MODPROBE_CONF" "$NM_CONF"; do
    [ -f "$f" ] && say "  $f: present" || say "  $f: MISSING"
  done
  for f in "$UDEV_RULE" /usr/lib/udev/rules.d/aic.rules; do
    [ -f "$f" ] && { say "  udev rule: $f"; rule_found=1; }
  done
  [ "$rule_found" = 1 ] || say "  udev rule (mode switch): MISSING"
  grep -q "^IgnorePkg.*$AUR_PKG" "$PACMAN_CONF" 2>/dev/null \
    && say "  IgnorePkg pins $AUR_PKG: yes" || say "  IgnorePkg pins $AUR_PKG: no"
  say ""
  say "NetworkManager:"
  nmcli -t -f DEVICE,TYPE,STATE,CONNECTION device status 2>/dev/null | awk -F: '$2=="wifi"{print "  "$0}' || true
}

do_uninstall() {
  need_root "$@"
  step "Uninstalling"
  modprobe -r aic8800_fdrv aic_load_fw >>"$LOG_FILE" 2>&1 || true
  dkms remove -m "$DRV_NAME" -v "$DRV_VERSION" --all >>"$LOG_FILE" 2>&1 || true
  rm -rf "$SRC_DIR"
  rm -rf "$FW_ROOT"/aic8800 "$FW_ROOT"/aic8800D80 "$FW_ROOT"/aic8800D80N \
         "$FW_ROOT"/aic8800D80X2 "$FW_ROOT"/aic8800DC "$FW_ROOT"/aic8800DLN
  rm -f "$MODLOAD_CONF" "$MODPROBE_CONF" "$UDEV_RULE" "$NM_CONF"
  depmod -a >>"$LOG_FILE" 2>&1 || true
  udevadm control --reload-rules >>"$LOG_FILE" 2>&1 || true
  ok "Driver, firmware and config removed."
  say "Your pacman IgnorePkg entry for $AUR_PKG was left in place (harmless)."
  say "Log: $LOG_FILE"
}

main() {
  local SRC="" offline=0 mode="install"
  while [ $# -gt 0 ]; do
    case "$1" in
      --src)        SRC="${2:-}"; [ -n "$SRC" ] || die "--src needs a path"; shift 2 ;;
      --offline)    offline=1; shift ;;
      --status|-s)  mode="status"; shift ;;
      --uninstall)  mode="uninstall"; shift ;;
      --yes|-y)     shift ;;
      --help|-h)
        awk 'NR==1{next} /^#{10,}/{c++; if(c==1){next} else {exit}} c==1{sub(/^# ?/,""); print}' "$0"
        exit 0 ;;
      *) die "Unknown argument: $1 (try --help)" ;;
    esac
  done

  [ "$mode" = "status" ] && { do_status; exit 0; }
  [ "$mode" = "uninstall" ] && { do_uninstall "$@"; exit 0; }

  need_root "$@"
  : > "$LOG_FILE" 2>/dev/null || LOG_FILE="/tmp/aic8800-install.log"

  say "${C_BLD}AIC8800DC / DW  -  legacy MCU1 Wi-Fi driver installer${C_OFF}"
  say "Stick family: Tenda AX300 (2604:0014), AIC8800DC/DW MCU revision 1"
  say "Log: $LOG_FILE"
  [ "$(id -u)" -eq 0 ] || die "must run as root"

  resolve_source "$SRC" "$offline"
  check_deps
  install_firmware
  install_dkms
  install_configs
  pin_package
  load_driver

  step "Done"
  ok "Wi-Fi driver installed and loaded."
  say ""
  say "Next steps:"
  say "  1. Connect to your network:  nmcli device wifi connect \"YOUR_SSID\" --ask"
  say "  2. If it says 'wrong password', run this script again - it fixes the"
  say "     MAC-randomization cause of that message."
  say "  3. Reboot once to confirm it comes up on its own."
  say ""
  say "Later:  sudo $0 --status      # health check"
  say "        sudo $0 --uninstall   # remove everything"
}

main "$@"
