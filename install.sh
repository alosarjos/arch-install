#!/usr/bin/env bash
#
# Arch Linux installer: GNOME on btrfs over LUKS2, two kernels as signed UKIs, Secure Boot with
# your own keys, and TPM2 + PIN unlock (the TPM2 part is finished later by arch-install-finish).
#
# Boot the official Arch ISO in UEFI mode, connect to the network and run:
#   curl -fsSL https://example.org/install.sh | bash
#
# It ERASES one whole disk, chosen by you and confirmed by typing its name. It asks everything
# first and touches the disk only after that confirmation. If it fails, run it again to start over.
#
# Everything runs from main(), called on the last line: a truncated download does nothing.

# Where the detection functions look and where the new system is mounted (the tests change them).
SYS=/sys
PROC=/proc
TARGET=/mnt

MAPPER=archlinux # name of the unlocked LUKS volume
KERNELS=(linux-zen linux-lts)
KBD_MODEL_MAP=/usr/share/systemd/kbd-model-map # console keymap -> XKB layout
GLIBC_LOCALES=/usr/share/i18n/SUPPORTED
MIN_SYSTEM_GIB=30 # smallest root filesystem, without the swap file

# ---------------------------------------------------------------------------------------------
# Packages
# ---------------------------------------------------------------------------------------------

# Installed first: the tools needed to create the keys before any kernel is installed.
BOOTSTRAP_PACKAGES=(base btrfs-progs sbctl systemd-ukify)

BASE_PACKAGES=(
  # Boot, kernel, storage and firmware
  "${KERNELS[@]}" dosfstools efibootmgr efitools fwupd nvme-cli plymouth smartmontools tpm2-tools
  # Network, printing and power
  cups firewall-config firewalld networkmanager tuned tuned-ppd wireless-regdb
  # Package management
  base-devel lostfiles pacman-contrib pkgstats reflector
  # Shell and command line
  bat btop chezmoi eza fish git git-delta jq kmscon less man-db man-pages neovim ripgrep rsync skim
  socat starship unrar wl-clipboard zip zoxide
  # Audio, video and graphics
  alsa-utils gst-libav gst-plugin-dav1d gst-plugin-va gst-thumbnailers libva-utils mesa-utils
  pipewire pipewire-alsa pipewire-jack pipewire-pulse
  # GNOME
  adw-gtk-theme baobab dconf-editor decibels extension-manager firefox gdm ghostty
  gnome-backgrounds gnome-calculator gnome-calendar gnome-characters gnome-clocks
  gnome-connections gnome-console gnome-contacts gnome-control-center gnome-disk-utility
  gnome-font-viewer gnome-logs gnome-menus gnome-remote-desktop gnome-shell gnome-system-monitor
  gnome-text-editor gnome-tweaks gnome-user-docs gnome-user-share gnome-weather grilo-plugins gvfs
  gvfs-afc gvfs-dnssd gvfs-goa gvfs-gphoto2 gvfs-mtp gvfs-nfs gvfs-onedrive gvfs-smb gvfs-wsdd
  loupe malcontent nautilus noto-fonts-cjk oo7 orca papers papirus-icon-theme resources rygel
  seahorse showtime simple-scan snapshot sushi ttf-nerd-fonts-symbols xdg-desktop-portal-gnome yelp
)

# Optional dependencies: installed too, but recorded as dependencies.
BASE_OPTIONAL=(bash-completion ghostty-nautilus noto-fonts rtkit)

# Application groups, one question each.
APP_GROUPS=(games office multimedia communication development browser)
declare -A APP_PACKAGES=(
  [games]="steam mangohud goverlay"
  [office]="libreoffice-fresh"
  [multimedia]="gimp gradia obs-studio spotify-launcher yt-dlp"
  [communication]="discord fractal polari telegram-desktop"
  [development]="android-tools ccache gdb github-cli glab podman podman-compose rust tree-sitter-cli zed"
  [browser]="chromium"
)

# ---------------------------------------------------------------------------------------------
# Messages and questions (stdin is the terminal, see the last line)
# ---------------------------------------------------------------------------------------------

STEP="starting"
DISK=""
DISK_TOUCHED=""
TTY_STATE=""

info() { printf '  %s\n' "$*"; }
warn() { printf '\e[1;33mWarning:\e[0m %s\n' "$*" >&2; }
die() {
  printf '\e[1;31mError:\e[0m %s\n' "$*" >&2
  exit 1
}
step() {
  STEP=$1
  printf '\n\e[1;34m==>\e[0m \e[1m%s\e[0m\n' "$1"
}

# ask VARIABLE "Question" "default" [validator]: the validator explains what is wrong itself.
ask() {
  local -n ask_result=$1
  local ask_reply
  while true; do
    read -r -p "$2${3:+ [$3]}: " ask_reply || die "No answer: the terminal was closed."
    ask_reply=${ask_reply:-$3}
    if "${4:-true}" "$ask_reply"; then
      # shellcheck disable=SC2034 # it is a reference to the caller's variable
      ask_result=$ask_reply
      return
    fi
  done
}

# ask_yes "Question" [y|n]: Enter takes the default (yes unless told otherwise).
ask_yes() {
  local reply default=${2:-y} hint='[Y/n]'
  [[ $default == y ]] || hint='[y/N]'
  while true; do
    read -r -p "$1 $hint " reply || die "No answer: the terminal was closed."
    case ${reply:-$default} in
      [yY] | [yY][eE][sS]) return 0 ;;
      [nN] | [nN][oO]) return 1 ;;
    esac
  done
}

# ask_secret VARIABLE "Name" [validator]: hidden and typed twice.
ask_secret() {
  local -n secret_result=$1
  local first second
  while true; do
    IFS= read -r -s -p "$2: " first || die "No answer: the terminal was closed."
    echo
    "${3:-valid_password}" "$first" || continue
    IFS= read -r -s -p "$2 (again): " second || die "No answer: the terminal was closed."
    echo
    if [[ $first == "$second" ]]; then
      # shellcheck disable=SC2034 # it is a reference to the caller's variable
      secret_result=$first
      return
    fi
    info "They don't match."
  done
}

# ---------------------------------------------------------------------------------------------
# Validators
# ---------------------------------------------------------------------------------------------

valid_password() {
  [[ -n $1 ]] || { info "It can't be empty."; return 1; }
}

# The boot screen uses the XKB layout, not the console keymap, and in some layouts it has these
# symbols on other keys or as dead keys: a passphrase with them could not be typed at boot.
valid_passphrase() {
  local LC_ALL=C refused="[\"'#^\`~|\\\\]"
  if ((${#1} < 8)) || [[ $1 == *[!\ -~]* || $1 =~ $refused ]]; then
    info "Use at least 8 characters: unaccented letters, digits, spaces and symbols, but none of"
    info "^ \` ~ ' \" # \\ | because they may be on another key when the computer starts."
    return 1
  fi
}

# Keymaps with an XKB equivalent that has the letters, digits and allowed symbols on the same keys.
# The ones left out differ in the digits or in common symbols.
supported_keymaps() {
  LC_ALL=C comm -12 <(localectl list-keymaps | LC_ALL=C sort) \
    <(awk '!/^#/ && NF { print $1 }' "$KBD_MODEL_MAP" | LC_ALL=C sort -u) |
    grep -vxE 'cz|cz-lat2|cz-us-qwertz|it2|lt|lt\.baltic|lt\.l4|sk-qwerty|sk-qwertz|tj_alt-UTF8'
}

valid_keymap() {
  if ! supported_keymaps | grep -xF -- "$1" >/dev/null; then
    info "Unknown keymap, or one that the boot screen can't reproduce. Choose one of these:"
    supported_keymaps | paste -sd' ' | fold -sw 90 | sed 's/^/    /'
    return 1
  fi
}

# Some locales are UTF-8 without saying so in the name, such as vi_VN
valid_locale() {
  if [[ ! $1 =~ ^[a-z]{2,3}_[A-Z]{2}(\.UTF-8)?$ ]] || ! grep -q "^${1/./\\.} UTF-8" "$GLIBC_LOCALES"; then
    info "Unknown locale. Examples: es_ES.UTF-8, en_GB.UTF-8, vi_VN. The list is in $GLIBC_LOCALES"
    return 1
  fi
}

valid_timezone() {
  if [[ $1 == /* || $1 == *..* || ! -f /usr/share/zoneinfo/$1 ]]; then
    info "Unknown time zone. Examples: Europe/Madrid, America/Bogota, UTC"
    return 1
  fi
}

valid_country() {
  if [[ ! $1 =~ ^[A-Z]{2}$ ]] || ! grep -q "^$1"$'\t' /usr/share/zoneinfo/iso3166.tab; then
    info "Use the two-letter code in capitals, such as ES, FR or US."
    return 1
  fi
}

# Runs the same query as reflector.timer will, so that a country without mirrors shows up now.
valid_mirrors() {
  if [[ ! $1 =~ ^[A-Z]{2}(,[A-Z]{2})*$ ]]; then
    info "Use two-letter codes separated by commas, such as ES,FR,DE."
    return 1
  fi
  info "Looking for the fastest mirrors..."
  if ! reflector "${REFLECTOR_OPTIONS[@]}" --country "$1" --save "$WORK/mirrorlist" 2>/dev/null ||
    ! grep -q '^Server' "$WORK/mirrorlist"; then
    info "No up-to-date mirrors found there. Add a neighbouring country."
    return 1
  fi
}

valid_hostname() {
  if [[ ! $1 =~ ^[a-zA-Z0-9]([a-zA-Z0-9-]{0,61}[a-zA-Z0-9])?$ ]]; then
    info "Use letters, digits and hyphens (up to 63 characters)."
    return 1
  fi
}

# Accounts that packages create later: a user with one of these names would clash with them.
RESERVED_USERS=" alpm avahi brltty colord cups flatpak fwupd gdm geoclue git gnome-remote-desktop
 malcontent-timer-ext-agent malcontent-timerd malcontent-webd nm-openconnect nm-openvpn openvpn
 partimag passim pcscd polkitd rpc rpcuser rtkit saned spice-webdavd tss usbmux "

valid_username() {
  if [[ ! $1 =~ ^[a-z_][a-z0-9_-]{0,30}$ ]]; then
    info "Use lower-case letters, digits, - and _, starting with a letter."
    return 1
  fi
  if getent passwd "$1" >/dev/null || getent group "$1" >/dev/null ||
    [[ $RESERVED_USERS == *[[:space:]]"$1"[[:space:]]* ]]; then
    info "That name belongs to a system account."
    return 1
  fi
}

valid_fullname() {
  if [[ $1 == *[:,=]* ]]; then
    info "It can't contain the characters : , ="
    return 1
  fi
}

valid_swap() {
  local max=$(($(lsblk -dnbo SIZE "$DISK") / 1024 ** 3 - MIN_SYSTEM_GIB - 1))
  if [[ ! $1 =~ ^[1-9][0-9]{0,3}$ ]] || (($1 > max)); then
    info "Use a whole number from 1 to $max."
    return 1
  fi
}

# ---------------------------------------------------------------------------------------------
# Hardware detection: reads only $SYS and $PROC (the ISO has no lspci)
# ---------------------------------------------------------------------------------------------

read_file() { [[ -r $1 ]] && cat -- "$1" 2>/dev/null; }

cpu_vendor() { awk -F': ' '/^vendor_id/ { print $2; exit }' "$PROC/cpuinfo"; }

mem_kib() { awk '/^MemTotal:/ { print $2 }' "$PROC/meminfo"; }

# Half the RAM, in GiB. MemTotal is a bit less than the installed memory, hence rounding up.
swap_gib() { echo $((($(mem_kib) + 2 * 1024 ** 2 - 1) / (2 * 1024 ** 2))); }

# 1.25 % of the RAM; from 64 GB on, 1 % already is a large enough margin.
watermark_scale_factor() {
  if (($(mem_kib) >= 60 * 1024 ** 2)); then echo 100; else echo 125; fi
}

is_laptop() {
  local battery
  case $(read_file "$SYS/class/dmi/id/chassis_type") in
    8 | 9 | 10 | 11 | 14 | 30 | 31 | 32) return 0 ;;
  esac
  for battery in "$SYS"/class/power_supply/BAT*; do
    [[ -e $battery ]] && return 0
  done
  return 1
}

driver_of() {
  if [[ -e $1/driver ]]; then basename "$(readlink -f "$1/driver")"; else echo none; fi
}

# One line per PCI device: vendor device class driver, such as "0x1002 0x747e 0x030000 amdgpu".
pci_devices() {
  local dev
  for dev in "$SYS"/bus/pci/devices/*; do
    [[ -e $dev/vendor ]] || continue
    echo "$(<"$dev/vendor") $(<"$dev/device") $(<"$dev/class") $(driver_of "$dev")"
  done
}

has_nvidia() { pci_devices | awk '$1 == "0x10de" && $3 ~ /^0x03/ { found = 1 } END { exit !found }'; }

microcode_packages() {
  case $(cpu_vendor) in
    AuthenticAMD) echo amd-ucode ;;
    GenuineIntel) echo intel-ucode ;;
  esac
}

# Hardware watchdog driver to blacklist, next to nowatchdog on the kernel command line.
watchdog_module() {
  case $(cpu_vendor) in
    AuthenticAMD) echo sp5100_tco ;;
    GenuineIntel) echo iTCO_wdt ;;
  esac
}

# Mesa Vulkan drivers by name (used for the 64 and the 32-bit packages). Software rendering is
# the fallback, because without any of them pacman would pick the proprietary NVIDIA driver.
vulkan_drivers() {
  pci_devices | awk '
    $3 !~ /^0x03/ { next }
    $1 == "0x1002" { print "radeon"; found = 1 }
    $1 == "0x8086" { print "intel"; found = 1 }
    $1 == "0x10de" { print "nouveau"; found = 1 }
    END { if (!found) print "swrast" }' | sort -u
}

# Hardware video decoding: Mesa covers AMD, Intel needs its own driver (another one before Broadwell).
video_packages() {
  pci_devices | awk '
    $1 != "0x8086" || $3 !~ /^0x03/ { next }
    $2 ~ /^0x(004|01[0-6]|04|0a[0-3]|0c|0d[0-3]|0f3|2|a0)/ { print "libva-intel-driver"; next }
    { print "intel-media-driver"; print "vpl-gpu-rt" }' | sort -u
}

# Firmware by driver name, for adapters that aren't on the PCI bus.
firmware_by_driver() {
  case $1 in
    rtw* | rtl* | r8152 | r8188eu | r8712u) echo linux-firmware-realtek ;;
    mt76* | mt79* | rt2* | rt7*) echo linux-firmware-mediatek ;;
    ath* | ar5523 | carl9170) echo linux-firmware-atheros ;;
    brcm*) echo linux-firmware-broadcom ;;
    mwifiex*) echo linux-firmware-marvell ;;
    asix | ax88179_178a | cdc_* | dm9601 | ipheth | lan78xx | mcs7830 | pegasus | r815x | rndis_host | smsc*) ;;
    *) echo "unknown network driver $1" ;;
  esac
}

# Prints a package per line, or "unknown ..." for a device that may need firmware we can't name.
firmware_candidates() {
  local vendor device class driver dev wireless=""

  while read -r vendor device class driver; do
    case $class:$vendor in
      0x03*:0x1002)
        [[ $driver == radeon ]] || echo linux-firmware-amdgpu
        [[ $driver == amdgpu ]] || echo linux-firmware-radeon
        ;;
      0x03*:0x8086) echo linux-firmware-intel ;;
      0x03*:0x10de) echo linux-firmware-nvidia ;;
      # Virtual displays: QEMU (three kinds), VMware, VirtualBox, Hyper-V, Cirrus. Server BMCs.
      0x03*:0x1234 | 0x03*:0x1af4 | 0x03*:0x1b36 | 0x03*:0x15ad | 0x03*:0x80ee) ;;
      0x03*:0x1414 | 0x03*:0x1013 | 0x03*:0x1a03 | 0x03*:0x102b) ;;

      0x0280*:*)
        wireless=1
        case $vendor in
          0x8086) echo linux-firmware-intel ;;
          0x10ec) echo linux-firmware-realtek ;;
          0x14c3 | 0x1814) echo linux-firmware-mediatek ;;
          0x168c | 0x17cb) echo linux-firmware-atheros ;;
          0x14e4) echo linux-firmware-broadcom ;;
          0x11ab | 0x1b4b) echo linux-firmware-marvell ;;
          *) echo "unknown wireless card $vendor:$device" ;;
        esac
        ;;

      # Wired Intel: only these two drivers load firmware.
      0x02*:0x8086) case $driver in e100 | ice) echo linux-firmware-intel ;; esac ;;
      0x02*:0x10ec) echo linux-firmware-realtek ;;
      0x02*:0x14e4) echo linux-firmware-broadcom ;;
      0x02*:0x15b3) echo linux-firmware-mellanox ;;
      0x02*:0x1077 | 0x0c04*:0x1077) echo linux-firmware-qlogic ;;
      0x02*:0x177d) echo linux-firmware-liquidio ;;
      0x02*:0x19ee) echo linux-firmware-nfp ;;
      # Without firmware: Aquantia, Atheros (alx), Marvell (sky2), Motorcomm, NVIDIA, VIA, Wangxun,
      # AMD (pcnet), virtio, VMware, Amazon, Google, Hyper-V.
      0x02*:0x1d6a | 0x02*:0x1969 | 0x02*:0x11ab | 0x02*:0x1f0a | 0x02*:0x10de | 0x02*:0x1106) ;;
      0x02*:0x8088 | 0x02*:0x1022 | 0x02*:0x1af4 | 0x02*:0x15ad | 0x02*:0x1d0f | 0x02*:0x1ae0) ;;
      0x02*:0x1414) ;;

      0x03*:* | 0x02*:* | 0x0c04*:*) echo "unknown device $vendor:$device" ;;

      # Audio with a DSP
      0x0401*:0x8086 | 0x0480*:0x8086 | 0x0480*:0x1022) echo sof-firmware ;;
      # Neural processing units
      0x1200*:0x8086) echo linux-firmware-intel ;;
      0x1180*:0x1022 | 0x1200*:0x1022)
        case $device in 0x1502 | 0x17f0) echo linux-firmware-amd ;; esac
        ;;
    esac
  done < <(pci_devices)

  # USB and SDIO network adapters
  for dev in "$SYS"/class/net/*/device; do
    [[ -e $dev/subsystem ]] || continue
    case $(basename "$(readlink -f "$dev/subsystem")") in
      usb | sdio) firmware_by_driver "$(driver_of "$dev")" ;;
    esac
  done

  # Bluetooth adapters. Some vendor IDs belong to whoever assembled the module: then the chip is
  # the same as the wireless card's.
  for dev in "$SYS"/bus/usb/devices/*:*; do
    [[ $(read_file "$dev/bInterfaceClass")$(read_file "$dev/bInterfaceSubClass") == e001 ]] || continue
    vendor=$(read_file "${dev%:*}/idVendor") || continue
    case $vendor in
      8087) echo linux-firmware-intel ;;
      0bda) echo linux-firmware-realtek ;;
      0e8d) echo linux-firmware-mediatek ;;
      0cf3) echo linux-firmware-atheros ;;
      0a5c) echo linux-firmware-broadcom ;;
      0a12) ;;
      *) [[ $wireless ]] || echo "unknown Bluetooth adapter $vendor" ;;
    esac
  done

  # Laptop speaker amplifiers
  for dev in "$SYS"/bus/acpi/devices/* "$SYS"/bus/soundwire/devices/*; do
    case ${dev##*/} in
      CSC* | CLSA* | sdw:*:01fa:*) echo linux-firmware-cirrus ;;
      TIAS* | TXNW* | sdw:*:0102:*) echo linux-firmware-ti ;;
      AWDZ*) echo linux-firmware-other ;;
    esac
  done
}

# The firmware subpackages for this machine, plus the full set if some device is unknown.
firmware_packages() {
  local line
  while read -r line; do
    if [[ $line == unknown* ]]; then
      warn "${line/unknown/Unknown}: installing the full linux-firmware."
      echo linux-firmware
    else
      echo "$line"
    fi
  done < <(firmware_candidates | sort -u) | sort -u
}

# One line per wired PCI card: interface MAC vendor:device speed (-1 without a link).
wired_cards() {
  local dev speed
  for dev in "$SYS"/class/net/*; do
    [[ -e $dev/device/vendor && $(read_file "$dev/type") == 1 ]] || continue
    [[ ! -e $dev/wireless && ! -e $dev/phy80211 ]] || continue
    speed=$(read_file "$dev/speed") || speed=-1
    echo "${dev##*/} $(<"$dev/address") $(<"$dev/device/vendor"):$(<"$dev/device/device") $speed"
  done
}

# Largest TCP buffer for the fastest wired link; nothing below 1 Gbps or on Wi-Fi, where the
# kernel's default is enough.
tcp_buffer_max() {
  local speed
  speed=$(wired_cards | awk '$4 > max { max = $4 } END { print max + 0 }')
  if ((speed >= 5000)); then
    echo 67108864
  elif ((speed >= 1000)); then
    echo 33554432
  fi
}

# "same" for the RX 7800 XT the overclock was tuned on, "other" for another RX 7800 XT / 7700 XT.
overclock_card() {
  local dev found=""
  for dev in "$SYS"/bus/pci/devices/*; do
    [[ $(read_file "$dev/vendor"):$(read_file "$dev/device") == 0x1002:0x747e ]] || continue
    found=other
    if [[ $(<"$dev/subsystem_vendor"):$(<"$dev/subsystem_device") == 0x148c:0x2427 ]]; then
      found=same
      break
    fi
  done
  echo "$found"
}

# ---------------------------------------------------------------------------------------------
# Values derived from the answers
# ---------------------------------------------------------------------------------------------

# Prints "layout variant options" for a supported keymap ("-" when empty), from the table that
# systemd-localed uses. Where the letters aren't Latin, "us" goes first: the boot screen starts with
# the first layout, and the passphrase needs it. Both Shift keys together switch to the other one.
xkb_for_keymap() {
  awk -v keymap="$1" '
    $1 != keymap { next }
    {
      layout = $2; options = $5
      if (layout ~ /,us$/) layout = "us," substr(layout, 1, length(layout) - 3)
      else if (layout == "il" || (layout == "rs" && $4 == "-")) layout = "us," layout
      if (layout !~ /,/) options = "-"
      else if (options !~ /grp:/) options = options ",grp:shifts_toggle"
      print layout, $4, options
      exit
    }' "$KBD_MODEL_MAP"
}

# language_pack PREFIX LOCALE: the package of the PREFIX- family for that locale, if there is one.
# The available packages are read from stdin.
language_pack() {
  local lang=${2%%_*} region=${2#*_}
  region=${region%%.*}
  awk -v prefix="$1-" -v lang="$lang" -v region="${region,,}" '
    index($0, prefix) != 1 { next }
    { name = substr($0, length(prefix) + 1) }
    name == lang "-" region { exact = $0 }
    name == lang { plain = $0 }
    # Spanish from a country without its own pack: any Spanish is better than English.
    index(name, lang "-") == 1 && (!similar || name == lang "-" lang) { similar = $0 }
    END {
      if (exact) print exact
      else if (plain) print plain
      else if (lang != "en" && similar) print similar
    }'
}

# ---------------------------------------------------------------------------------------------
# Disks
# ---------------------------------------------------------------------------------------------

# The disk that holds the live medium, also when it was copied to RAM.
live_disk() {
  local source uuid
  source=$(findmnt -no SOURCE /run/archiso/bootmnt) || {
    uuid=$(sed -n 's/.*archisosearchuuid=\([^ ]*\).*/\1/p' /proc/cmdline)
    source=$(blkid -U "$uuid") || return 0
  }
  lsblk -nrspo NAME,TYPE "$source" | awk '$2 == "disk" { print $1; exit }'
}

# Disks that can be erased, one path per line.
candidate_disks() {
  local live path type ro size
  live=$(live_disk)
  while read -r path type ro size; do
    [[ $type == disk && $ro == 0 && $path != "$live" ]] || continue
    [[ ! $path =~ ^/dev/(zram|ram|fd|nbd|mmcblk[0-9]+boot) ]] || continue
    ((size / 1024 ** 3 > MIN_SYSTEM_GIB + 1)) || continue
    echo "$path"
  done < <(lsblk -dnrbo PATH,TYPE,RO,SIZE)
}

# Mounted, used as swap, or part of an active LVM, RAID or LUKS volume.
disk_in_use() {
  lsblk -nro TYPE,MOUNTPOINTS "$1" | awk '$1 !~ /^(disk|part)$/ || NF > 1 { used = 1 } END { exit !used }'
}

partition_path() {
  if [[ $1 == *[0-9] ]]; then echo "$1p$2"; else echo "$1$2"; fi
}

# ---------------------------------------------------------------------------------------------
# Writing files in the new system
# ---------------------------------------------------------------------------------------------

# write_file PATH [MODE] < content
write_file() { install -D -m "${2:-644}" /dev/stdin "$TARGET$1"; }

# set_line PATH SED_EXPRESSION LINE: edit a packaged file and make sure LINE is there afterwards.
set_line() {
  sed -i "$2" "$TARGET$1"
  grep -qxF -- "$3" "$TARGET$1" || die "Could not set '$3' in $1: the packaged file has changed."
}

write_boot_config() {
  local hooks kernel

  printf 'KEYMAP=%s\nXKBLAYOUT=%s\n' "$KEYMAP" "$XKB_LAYOUT" | write_file /etc/vconsole.conf
  [[ $XKB_VARIANT == - ]] || echo "XKBVARIANT=$XKB_VARIANT" >>"$TARGET/etc/vconsole.conf"
  [[ $XKB_OPTIONS == - ]] || echo "XKBOPTIONS=$XKB_OPTIONS" >>"$TARGET/etc/vconsole.conf"

  write_file /etc/cmdline.d/10-root.conf <<EOF
# Root on btrfs over LUKS. arch-install-finish adds fixate-volume-key= after enrolling the TPM2.
rd.luks.name=$LUKS_UUID=$MAPPER
rd.luks.options=$LUKS_UUID=tpm2-device=auto,tpm2-measure-pcr=yes
root=/dev/mapper/$MAPPER
rootflags=subvol=@
rw
EOF
  write_file /etc/cmdline.d/20-security.conf <<'EOF'
# Kernel lockdown: blocks unsigned modules, MSR writes, /dev/mem, hibernation
lockdown=integrity
EOF
  if [[ $OVERCLOCK ]]; then
    write_file /etc/cmdline.d/30-gpu.conf <<'EOF'
# Enable amdgpu OverDrive, needed by amdgpu-oc.service
amdgpu.ppfeaturemask=0xfff7ffff
EOF
  fi
  write_file /etc/cmdline.d/40-system.conf <<'EOF'
# No legacy serial ports to probe
8250.nr_uarts=0
# Disable hardware/soft watchdogs
nowatchdog
EOF
  write_file /etc/cmdline.d/90-quiet.conf <<'EOF'
# Silent boot
quiet splash loglevel=3 rd.udev.log_level=3
EOF

  # keyboard before autodetect: every keyboard driver goes in, not only those connected now
  hooks="autodetect microcode modconf kms keyboard sd-vconsole"
  if is_laptop; then hooks="keyboard autodetect microcode modconf kms sd-vconsole"; fi
  write_file /etc/mkinitcpio.conf.d/10-hooks.conf <<EOF
# systemd initrd + Plymouth (TPM2 PIN prompt) + LUKS (sd-encrypt); no fsck (btrfs)
HOOKS=(base systemd plymouth $hooks block sd-encrypt filesystems)
EOF
  # The stock preset, but building a UKI in the ESP instead of an initramfs in /boot
  for kernel in "${KERNELS[@]}"; do
    write_file "/etc/mkinitcpio.d/$kernel.preset" <<EOF
# mkinitcpio preset file for the '$kernel' package

#ALL_config="/etc/mkinitcpio.conf"
ALL_kver="/boot/vmlinuz-$kernel"
#ALL_kerneldest="/boot/vmlinuz-$kernel"

PRESETS=('default')
#PRESETS=('default' 'fallback')

#default_config="/etc/mkinitcpio.conf"
#default_image="/boot/initramfs-$kernel.img"
default_uki="/efi/EFI/Linux/arch-$kernel.efi"
default_options="--splash /usr/share/systemd/bootctl/splash-arch.bmp"

#fallback_config="/etc/mkinitcpio.conf"
#fallback_image="/boot/initramfs-$kernel-fallback.img"
#fallback_uki="/efi/EFI/Linux/arch-$kernel-fallback.efi"
#fallback_options="-S autodetect"
EOF
  done

  write_file /etc/kernel/uki.conf <<'EOF'
[UKI]
SignInitrdPCRs=yes

[PCRSignature:all]
PCRPrivateKey=/etc/systemd/tpm2-pcr-private-key.pem
PCRPublicKey=/etc/systemd/tpm2-pcr-public-key.pem
EOF
}

write_fstab() {
  local root="UUID=$ROOT_UUID" options="rw,noatime,compress=zstd:1" entry
  {
    echo "# Static information about the filesystems. See fstab(5) for details."
    echo "# <file system> <dir> <type> <options> <dump> <pass>"
    for entry in "${SUBVOLUMES[@]}"; do
      echo "$root ${entry#*:} btrfs $options,subvol=/${entry%%:*} 0 0"
    done
    echo "$root /swap btrfs rw,noatime,subvol=/@swap 0 0"
    echo "UUID=$ESP_UUID /efi vfat rw,nosuid,nodev,noexec,relatime,fmask=0177,dmask=0077 0 2"
    echo "/swap/swapfile none swap defaults 0 0"
  } | write_file /etc/fstab
}

write_sysctl() {
  local buffer
  buffer=$(tcp_buffer_max)
  {
    cat <<'EOF'
# Congestion control and queue: BBR, with fq for the pacing it is designed for
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr

# Don't go back to slow start when an idle connection is used again
net.ipv4.tcp_slow_start_after_idle = 0

# Probe the MTU, so that connections don't hang where "fragmentation needed" is blocked
net.ipv4.tcp_mtu_probing = 1
EOF
    if [[ $buffer ]]; then
      cat <<EOF

# Larger limits for the buffer autotuning, by the speed of the wired link
net.core.rmem_max = $buffer
net.core.wmem_max = $buffer
net.ipv4.tcp_wmem = 4096 65536 $buffer
EOF
    fi
  } | write_file /etc/sysctl.d/99-network-optimization.conf

  write_file /etc/sysctl.d/99-sysrq.conf <<'EOF'
# SysRq limited to what REISUB needs:
# 4 (keyboard) + 16 (sync) + 32 (remount ro) + 64 (signals) + 128 (reboot)
kernel.sysrq = 244
EOF

  write_file /etc/sysctl.d/99-vm-tuning.conf <<EOF
# zswap in front of the swap file: swapping costs about the same as reading files again (100 = equal)
vm.swappiness = 100
vm.vfs_cache_pressure = 75

# No swap readahead: with compressed pages it only adds latency
vm.page-cluster = 0

# Reclaim early, in the background and without bursts, so that applications don't stop to do it
vm.watermark_boost_factor = 0
vm.watermark_scale_factor = $(watermark_scale_factor)

# Writeback limits in bytes: no stalls when copying to slow disks
vm.dirty_bytes = 268435456
vm.dirty_background_bytes = 134217728
EOF
}

write_systemd_config() {
  write_file /etc/systemd/journald.conf.d/00-journal-size.conf <<'EOF'
[Journal]
SystemMaxUse=500M
EOF
  write_file /etc/systemd/system.conf.d/10-timeout.conf <<'EOF'
[Manager]
DefaultTimeoutStopSec=45s
EOF
  write_file /etc/systemd/user.conf.d/10-timeout.conf <<'EOF'
[Manager]
DefaultTimeoutStopSec=45s
EOF

  # systemd-oomd: kill inside the user session under memory pressure, and anywhere when swap runs out
  write_file /etc/systemd/oomd.conf.d/10-oomd-defaults.conf <<'EOF'
[OOM]
DefaultMemoryPressureDurationSec=20s
EOF
  write_file /etc/systemd/system/-.slice.d/10-oomd-root-slice-defaults.conf <<'EOF'
[Slice]
ManagedOOMSwap=kill
EOF
  write_file /etc/systemd/system/user@.service.d/10-oomd-user-service-defaults.conf <<'EOF'
[Service]
ManagedOOMMemoryPressure=kill
ManagedOOMMemoryPressureLimit=50%
EOF
  write_file /etc/systemd/user/-.slice.d/10-oomd-memory-pressure.conf <<'EOF'
# Same policy as user@.service: without it, a user daemon-reload drops the session from oomd (systemd#43174)
[Slice]
ManagedOOMMemoryPressure=kill
ManagedOOMMemoryPressureLimit=50%
EOF
}

write_link_files() {
  local name mac id speed
  while read -r name mac id speed; do
    {
      cat <<EOF
# Ring sizes set by udev while the interface is still down, so the link isn't renegotiated.
# The three policies are copied from 99-default.link, which this file replaces for this card.
[Match]
MACAddress=$mac

[Link]
NamePolicy=keep kernel database onboard slot path
AlternativeNamesPolicy=database onboard slot path mac
MACAddressPolicy=persistent
RxBufferSize=max
TxBufferSize=max
EOF
      # Intel I225-V: advertise only 1000/2500, so that the PHY can't fall back to 100 Mbps when
      # gigabit training fails.
      if [[ $id == 0x8086:0x15f3 ]]; then
        printf 'AutoNegotiation=yes\nAdvertise=1000baset-full 2500baset-full\n'
      fi
    } | write_file "/etc/systemd/network/10-$name.link"
  done < <(wired_cards)
}

write_device_config() {
  local module
  write_file /etc/udev/rules.d/60-ioschedulers.rules <<'EOF'
# HDD
ACTION=="add|change", KERNEL=="sd[a-z]*", ATTR{queue/rotational}=="1", ATTR{queue/scheduler}="bfq"

# SSD
ACTION=="add|change", KERNEL=="sd[a-z]*|mmcblk[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="bfq"

# NVMe SSD
ACTION=="add|change", KERNEL=="nvme[0-9]*", ENV{DEVTYPE}=="disk", ATTR{queue/scheduler}="none"
EOF
  # Peripherals configured from the browser or the session: access for the active user only
  write_file /etc/udev/rules.d/50-evo80.rules <<'EOF'
SUBSYSTEM=="usb", ATTRS{idVendor}=="36b0", ATTRS{idProduct}=="300e", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="36b0", ATTRS{idProduct}=="300e", MODE="0660", TAG+="uaccess"
EOF
  write_file /etc/udev/rules.d/50-fractal.rules <<'EOF'
# Fractal Scape dongle (36bc:0001): access for the active session user only
SUBSYSTEM=="usb", ATTRS{idVendor}=="36bc", MODE="0660", TAG+="uaccess"
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="36bc", MODE="0660", TAG+="uaccess"
EOF
  write_file /etc/udev/rules.d/70-keychron.rules <<'EOF'
# Keychron (USB vendor 0x3434): give the active seat user access so Chrome's
# WebHID/WebUSB (Keychron Launcher) can talk to keyboards and the Ultra-Link receiver.
# Must sort before 73-seat-late.rules for TAG+="uaccess" to take effect.
SUBSYSTEM=="hidraw", ATTRS{idVendor}=="3434", TAG+="uaccess"
SUBSYSTEM=="usb", ATTR{idVendor}=="3434", TAG+="uaccess"
EOF
  module=$(watchdog_module)
  if [[ $module ]]; then
    echo "blacklist $module" | write_file /etc/modprobe.d/blacklist-watchdog.conf
  fi
}

write_desktop_config() {
  {
    cat <<EOF
# Written by systemd-localed(8), read by systemd-localed and Xorg. It's
# probably wise not to edit this file manually. Use localectl(1) to
# update this file.
Section "InputClass"
        Identifier "system-keyboard"
        MatchIsKeyboard "on"
        Option "XkbLayout" "$XKB_LAYOUT"
EOF
    [[ $XKB_VARIANT == - ]] || echo "        Option \"XkbVariant\" \"$XKB_VARIANT\""
    [[ $XKB_OPTIONS == - ]] || echo "        Option \"XkbOptions\" \"$XKB_OPTIONS\""
    echo EndSection
  } | write_file /etc/X11/xorg.conf.d/00-keyboard.conf
  echo "font-name=Adwaita Mono" | write_file /etc/kmscon/kmscon.conf
  # Symbols for the shell prompt and eza: the font package leaves this step to the user
  ln -sf /usr/share/fontconfig/conf.avail/10-nerd-font-symbols.conf "$TARGET/etc/fonts/conf.d/"
  # kmscon on the text consoles opened with Ctrl+Alt+F3 and up; tty1 keeps its plain getty
  ln -sf /usr/lib/systemd/system/kmsconvt@.service "$TARGET/etc/systemd/system/autovt@.service"
}

write_pacman_config() {
  set_line /etc/pacman.conf 's/^#Color$/Color\nILoveCandy/' Color
  set_line /etc/pacman.conf 's/^#VerbosePkgLists$/VerbosePkgLists/' VerbosePkgLists
  set_line /etc/pacman.conf '/^#\[multilib\]$/,/^#Include/ s/^#//' '[multilib]'

  write_file /etc/xdg/reflector/reflector.conf <<EOF
# Nearby HTTPS mirrors synced in the last 12 h, fastest 10 of the 20 most recent
--save /etc/pacman.d/mirrorlist
--protocol https
--country $MIRROR_COUNTRIES
--age 12
--latest 20
--sort rate
--number 10
EOF
  write_file /etc/pacman.d/hooks/95-systemd-boot.hook <<'EOF'
[Trigger]
Type = Package
Operation = Upgrade
Target = systemd

[Action]
Description = Gracefully upgrading systemd-boot...
When = PostTransaction
Exec = /usr/bin/systemctl restart systemd-boot-update.service
EOF
  write_file /etc/pacman.d/hooks/zzz-reboot-advice.hook <<'EOF'
# Report whether the transaction needs nothing, service restarts, a soft-reboot or a reboot.
# Named zzz-* so it sorts after zz-sbctl.hook and runs last. It only prints advice.
[Trigger]
Operation = Install
Operation = Upgrade
Operation = Remove
Type = Package
Target = *

[Action]
Description = Checking whether a restart or reboot is needed...
When = PostTransaction
Exec = /usr/local/bin/pacman-reboot-advice --hook
NeedsTargets
EOF
}

write_service_config() {
  set_line /etc/bluetooth/main.conf 's/^#AutoEnable=true$/AutoEnable=false/' AutoEnable=false
  set_line /etc/firewalld/firewalld.conf 's/^IPv6_rpfilter=.*/IPv6_rpfilter=loose/' IPv6_rpfilter=loose
  # fwupd's EFI binary is signed with our keys, so it doesn't need shim
  printf '\n[uefi_capsule]\nDisableShimForSecureBoot=true\n' >>"$TARGET/etc/fwupd/fwupd.conf"
  sed -i "s/^#\(WIRELESS_REGDOM=\"$COUNTRY\"\)/\1/" "$TARGET/etc/conf.d/wireless-regdom"
  grep -q '^WIRELESS_REGDOM=' "$TARGET/etc/conf.d/wireless-regdom" ||
    echo "WIRELESS_REGDOM=\"$COUNTRY\"" >>"$TARGET/etc/conf.d/wireless-regdom"
  echo balanced >"$TARGET/etc/tuned/active_profile"
  echo balanced >"$TARGET/etc/tuned/ppd_base_profile"
  echo manual >"$TARGET/etc/tuned/profile_mode"
  echo '%wheel ALL=(ALL:ALL) ALL' | write_file /etc/sudoers.d/10-wheel 440
}

write_overclock() {
  write_file /usr/local/bin/amdgpu-oc 755 <<'AMDGPU_OC'
#!/usr/bin/env bash
#
# amdgpu-oc: apply the RX 7800 XT overclock/undervolt at boot (amdgpu-oc.service).
#
# All OD settings (fan curve, clocks, voltage) share one table in the driver.
# Each commit tells the PMFW to apply only the features edited since the last
# commit and it drops the others (drm/amd #3625), so stage everything and
# commit only once.

set -euo pipefail

# Fan curve points: "<hotspot °C> <fan %>", indexed 0..4 in order
readonly FAN_CURVE=("50 35" "60 40" "70 45" "80 50" "90 60")
readonly SCLK_MAX=2550       # MHz
readonly MCLK_MAX=1250       # MHz
readonly VOLTAGE_OFFSET=-140 # mV
readonly POWER_CAP_W=212     # W (driver minimum)

write() { printf '%s\n' "$2" >"$1"; }

# The PCI address changes between machines: find the card by its ID (1002:747e)
find_device() {
  local dev
  for dev in /sys/bus/pci/devices/*; do
    if [[ $(<"$dev/vendor") == 0x1002 && $(<"$dev/device") == 0x747e ]]; then
      printf '%s\n' "$dev"
      return
    fi
  done
  echo "No RX 7800 XT (1002:747e) found" >&2
  return 1
}

main() {
  local device od fan i hwmon
  device=$(find_device)
  od=$device/pp_od_clk_voltage
  fan=$device/gpu_od/fan_ctrl/fan_curve

  for i in "${!FAN_CURVE[@]}"; do
    write "$fan" "$i ${FAN_CURVE[i]}"
  done
  write "$od" "s 1 $SCLK_MAX"
  write "$od" "m 1 $MCLK_MAX"
  write "$od" "vo $VOLTAGE_OFFSET"
  write "$od" c
  echo "OD applied: sclk $SCLK_MAX MHz, mclk $MCLK_MAX MHz, offset $VOLTAGE_OFFSET mV, fan curve (°C→%) ${FAN_CURVE[*]/ /→}"

  # A cap above 236 W must be written before the OD commit instead
  for hwmon in "$device"/hwmon/hwmon*; do
    write "$hwmon/power1_cap" $((POWER_CAP_W * 1000000))
  done
  echo "Power cap set to $POWER_CAP_W W"
}

main "$@"
AMDGPU_OC
  write_file /etc/systemd/system/amdgpu-oc.service <<'EOF'
[Unit]
Description=AMD GPU Overclock / Voltage Configuration
DefaultDependencies=no
After=sysinit.target
Before=basic.target

[Service]
Type=oneshot
ExecStart=/usr/local/bin/amdgpu-oc
RemainAfterExit=yes

[Install]
WantedBy=sysinit.target
EOF
  write_file /etc/systemd/system/amdgpu-oc.service.d/hardening.conf <<'EOF'
# Sandbox for the OC script: it only writes sysfs under the dGPU.
# No ProtectKernelTunables=: it would make /sys read-only.
[Service]
ProtectSystem=strict
ProtectHome=yes
PrivateTmp=yes
PrivateDevices=yes
PrivateNetwork=yes
RestrictAddressFamilies=none
NoNewPrivileges=yes
CapabilityBoundingSet=
LockPersonality=yes
MemoryDenyWriteExecute=yes
RestrictNamespaces=yes
RestrictRealtime=yes
RestrictSUIDSGID=yes
SystemCallArchitectures=native
SystemCallFilter=@system-service
ProtectClock=yes
ProtectHostname=yes
ProtectKernelModules=yes
ProtectKernelLogs=yes
ProtectControlGroups=yes
ProtectProc=invisible
ProcSubset=pid
UMask=0077
EOF
}

write_reboot_advice() {
  write_file /usr/local/bin/pacman-reboot-advice 755 <<'REBOOT_ADVICE'
#!/usr/bin/env bash
# pacman-reboot-advice: after a pacman transaction, recommend one of
#   nothing to do < soft-reboot < reboot
# based on the packages in the transaction and on what is actually running.
# Internally a lower level (only services/apps run old code) is kept apart so the verbose
# report can name what to restart instead; it is advised as a soft-reboot.
#
# Usage: pacman-reboot-advice [--hook] [--verbose]
#   --hook     read the transaction's package names from stdin (alpm NeedsTargets) and print a
#              single line with the recommended action (it ends up in /var/log/pacman.log).
#   --verbose  with --hook, also print the reasons, commands and notes.
#   Without --hook stdin is ignored: only the running-kernel check and the process scan run,
#   and the full report is printed, so the advice can be shown again later with its reasons
#   (run as root to see every process).
#
# It only reports: it never reboots or restarts anything, and it always exits 0.
#
# Test-only overrides (environment):
#   PRA_PROC     proc root            (default /proc)
#   PRA_MODULES  kernel modules root  (default /usr/lib/modules)
#   PRA_KERNEL   running kernel       (default /proc/sys/kernel/osrelease)
#   PRA_DBPATH   pacman DB path       (default /var/lib/pacman)
#   PRA_SELF     PID to start the ancestor walk from (default $$)

set -u
shopt -s nullglob
export LC_ALL=C

PROC=${PRA_PROC:-/proc}
MODULES=${PRA_MODULES:-/usr/lib/modules}
DBPATH=${PRA_DBPATH:-/var/lib/pacman}
SCAN_TIMEOUT=5

# Processes that ran this transaction and exit right after it: never count them.
WRAPPERS=" pacman sudo sudo-rs doas su run0 pkexec paru yay pikaur "
# System units that can't be restarted without ending the session or the bus.
UNSAFE_UNITS=" dbus.service dbus-broker.service display-manager.service gdm.service sddm.service lightdm.service greetd.service "
# Processes (comm, max 15 chars) that make up the session itself: only a logout/soft-reboot replaces them.
is_session_core() {
    case $1 in
        gnome-shell*|gnome-session*|Xwayland|mutter*|gsd-*|gdm*|systemd|"(sd-pam)"|dbus-broker*|dbus-daemon|\
        kwin*|plasmashell|ksmserver|startplasma*|sway|Hyprland|labwc|niri) return 0 ;;
    esac
    return 1
}

level=0
raise() { (( $1 > level )) && level=$1; return 0; }

reasons=()   # lines explaining the level
notes=()     # informational lines (don't change the level)

# Unique items with counts, capped: "gnome-shell, bash x3, +4 more".
summarize() {
    local -A count=()
    local -a order=()
    local c out="" n=0
    for c in "$@"; do
        [[ -v count[$c] ]] || order+=("$c")
        count[$c]=$(( ${count[$c]:-0} + 1 ))
    done
    for c in "${order[@]}"; do
        if (( n == 8 )); then out+=", +$(( ${#order[@]} - 8 )) more"; break; fi
        (( count[$c] > 1 )) && c+=" x${count[$c]}"
        out+="${out:+, }$c"
        n=$(( n + 1 ))
    done
    printf '%s' "$out"
}

# "systemctl restart a b" with shell-safe unit names.
restart_cmd() {
    local prefix=$1; shift
    printf '%s' "$prefix"
    printf ' %q' "$@"
}

main() {
    local targets=() t hook=0 verbose=0 arg
    for arg in "$@"; do
        case $arg in
            --hook) hook=1 ;;
            --verbose) verbose=1 ;;
        esac
    done
    (( hook )) || verbose=1
    if (( hook )); then
        while IFS= read -r t; do [[ -n $t ]] && targets+=("$t"); done
    fi

    if [[ -z ${PRA_PROC:-} ]]; then
        # Without /proc (plain chroot) nothing can be checked; inside arch-chroot, nothing applies.
        if [[ ! -e /proc/1 ]]; then
            echo "==> Reboot advice: skipped (no /proc)"; return 0
        fi
        if [[ -r /proc/1/root ]] && ! [[ / -ef /proc/1/root/ ]]; then
            echo "==> Reboot advice: skipped (running in a chroot)"; return 0
        fi
    fi

    # ---- Static rules (packages) ------------------------------------------------------
    local kernel="" kernel_gone=0
    if [[ -n ${PRA_KERNEL:-} ]]; then kernel=$PRA_KERNEL
    else read -r kernel 2>/dev/null < /proc/sys/kernel/osrelease; fi

    # The running kernel's vmlinuz is owned by its package; generated files (modules.dep...)
    # may keep the directory alive after an upgrade, so test the file, not the directory.
    if [[ -n $kernel && ! -e $MODULES/$kernel/vmlinuz ]]; then
        kernel_gone=1
        reasons+=("running kernel $kernel was replaced or removed ($MODULES/$kernel/vmlinuz is gone)")
        raise 3
    fi

    local boot_pkgs=() initrd_pkgs=() kernel_pkgs=() other_kernels=()
    if (( ${#targets[@]} )); then
        # Index the local DB once: package name -> files list (removed packages have none).
        local -A db_of=() name_of=()
        local d n
        for d in "$DBPATH"/local/*/; do
            d=${d%/}; n=${d##*/}; n=${n%-*-*}
            db_of[$n]=$d/files
        done
        local all=() fw=() f
        for t in "${targets[@]}"; do
            f=${db_of[$t]:-}
            [[ -n $f && -r $f ]] || continue
            all+=("$f"); name_of[$f]=$t
            case $t in *-ucode|linux-firmware*|*-firmware) fw+=("$f") ;; esac
            [[ $t == systemd || $t == cryptsetup ]] && initrd_pkgs+=("$t")
        done
        if (( ${#all[@]} )); then
            # Boot-time-only payloads: microcode and firmware, loaded at boot / driver probe.
            if (( ${#fw[@]} )); then
                while IFS= read -r f; do boot_pkgs+=("${name_of[$f]}"); done < <(
                    grep -lE '^(usr/lib/firmware/.+[^/]|boot/.+[^/])$' "${fw[@]}" 2>/dev/null </dev/null)
            fi
            # Kernel packages; the ones that don't ship the running kernel aren't booted.
            local kf=()
            while IFS= read -r f; do kf+=("$f"); kernel_pkgs+=("${name_of[$f]}"); done < <(
                grep -lE '^usr/lib/modules/[^/]+/vmlinuz$' "${all[@]}" 2>/dev/null </dev/null)
            if (( ${#kf[@]} && ! kernel_gone )); then
                local -A running=()
                while IFS= read -r f; do running[$f]=1; done < <(
                    grep -lxF "usr/lib/modules/$kernel/vmlinuz" "${kf[@]}" 2>/dev/null </dev/null)
                for f in "${kf[@]}"; do [[ -v running[$f] ]] || other_kernels+=("${name_of[$f]}"); done
            fi
            # Content copied into the initrd/UKI: takes effect on the next full boot.
            while IFS= read -r f; do
                [[ " ${initrd_pkgs[*]} " == *" ${name_of[$f]} "* ]] || initrd_pkgs+=("${name_of[$f]}")
            done < <(grep -lE '^(usr/lib/initcpio/|etc/mkinitcpio)' "${all[@]}" 2>/dev/null </dev/null)
        fi
    fi
    (( kernel_gone && ${#kernel_pkgs[@]} )) && reasons+=("kernel package(s) in this transaction: ${kernel_pkgs[*]}")
    if (( ${#boot_pkgs[@]} )); then
        reasons+=("boot-time microcode/firmware updated: ${boot_pkgs[*]}")
        raise 3
    fi

    # ---- Process scan (deleted executable mappings under /usr/ and /opt/) -------------
    # Only executable mappings: code from binaries and libraries. Data files rewritten by
    # other hooks (icon/mime caches, gschemas, fonts) are skipped.
    local maps_files=("$PROC"/[0-9]*/maps) exe_links=("$PROC"/[0-9]*/exe)
    local raw_maps="" raw_exe="" rc_maps=0 rc_exe=0
    if (( ${#maps_files[@]} )); then
        raw_maps=$(timeout -k 1 "$SCAN_TIMEOUT" grep -sHF ' (deleted)' "${maps_files[@]}" 2>/dev/null </dev/null); rc_maps=$?
        raw_exe=$(timeout -k 1 "$SCAN_TIMEOUT" find "${exe_links[@]}" -maxdepth 0 -printf '%p\t%l\n' 2>/dev/null </dev/null); rc_exe=$?
    fi
    (( rc_maps >= 124 || rc_exe >= 124 )) && notes+=("process scan timed out after ${SCAN_TIMEOUT}s (hung mount?); results may be incomplete")

    local -A pid_files=()
    local pid path line
    while IFS=$'\t' read -r pid path; do
        [[ -n $pid ]] || continue
        [[ ${pid_files[$pid]:-} == *$'\n'"$path"$'\n'* ]] || pid_files[$pid]+=$'\n'"$path"$'\n'
    done < <(
        awk '$2 ~ /x/ && match($0, / \/(usr|opt)\/.* \(deleted\)$/) {
                 f = $1; sub(/\/maps:.*/, "", f); sub(/.*\//, "", f)
                 print f "\t" substr($0, RSTART + 1, RLENGTH - 11) }' <<< "$raw_maps"
        awk -F'\t' '$2 ~ /^\/(usr|opt)\/.* \(deleted\)$/ {
                 f = $1; sub(/\/exe$/, "", f); sub(/.*\//, "", f)
                 print f "\t" substr($2, 1, length($2) - 10) }' <<< "$raw_exe"
    )

    # Exclude this process and the transaction's own ancestors (pacman, sudo...).
    local -A skip=()
    local p=${PRA_SELF:-$$} comm ppid
    skip[$p]=1
    while :; do
        ppid=""
        while read -r line; do [[ $line == PPid:* ]] && { ppid=${line#PPid:}; ppid=${ppid//[[:space:]]/}; break; }; done 2>/dev/null < "$PROC/$p/status"
        [[ -n $ppid && $ppid != 0 && $ppid != 1 ]] || break
        comm=""; read -r comm 2>/dev/null < "$PROC/$ppid/comm"
        [[ $WRAPPERS == *" $comm "* ]] || break
        skip[$ppid]=1
        p=$ppid
    done

    # Mount namespace of each flagged PID: Flatpak apps, Steam's runtime and containers
    # have their own /usr, unrelated to pacman.
    local -A pid_ns=()
    local ref_ns="" nsl=()
    for pid in "${!pid_files[@]}"; do nsl+=("$PROC/$pid/ns/mnt"); done
    if (( ${#nsl[@]} )); then
        ref_ns=$(find "$PROC/1/ns/mnt" -maxdepth 0 -printf '%l' 2>/dev/null </dev/null)
        [[ -n $ref_ns || -n ${PRA_PROC:-} ]] || ref_ns=$(find /proc/self/ns/mnt -maxdepth 0 -printf '%l' 2>/dev/null </dev/null)
        while IFS=$'\t' read -r path line; do
            path=${path%/ns/mnt}; pid_ns[${path##*/}]=$line
        done < <(find "${nsl[@]}" -maxdepth 0 -printf '%p\t%l\n' 2>/dev/null </dev/null)
    fi

    local pid1="" core=() apps=() unsafe=() other=() other_short=() ignored=0 cg unit c parts=()
    local -A services=() user_services=() used_files=()
    for pid in "${!pid_files[@]}"; do
        [[ -v skip[$pid] ]] && continue
        cg=""; while IFS= read -r line; do [[ $line == 0::* ]] && cg=${line#0::}; done 2>/dev/null < "$PROC/$pid/cgroup"
        [[ -n $cg ]] || continue                # exited during the scan
        comm="?"; read -r comm 2>/dev/null < "$PROC/$pid/comm"
        # Last .service/.scope component of the cgroup path is the unit.
        unit=""
        IFS=/ read -ra parts <<< "$cg"
        for c in "${parts[@]}"; do [[ $c == *.service || $c == *.scope ]] && unit=$c; done

        if [[ -n $ref_ns && -n ${pid_ns[$pid]:-} && ${pid_ns[$pid]} != "$ref_ns" && $cg != /system.slice/* ]]; then
            ignored=$(( ignored + 1 )); continue
        fi
        while IFS= read -r path; do [[ -n $path ]] && used_files[$path]=1; done <<< "${pid_files[$pid]}"

        if [[ $pid == 1 || $cg == /init.scope ]]; then
            pid1="$comm"; raise 2
        elif [[ $cg == /user.slice/* ]]; then
            if is_session_core "$comm"; then
                core+=("$comm"); raise 2
            elif [[ $cg == */user@*.service/* && $unit == *.service ]]; then
                user_services[$unit]+="$comm"$'\n'; raise 1
            else
                apps+=("$comm"); raise 1
            fi
        elif [[ $UNSAFE_UNITS == *" $unit "* ]] || [[ $comm == dbus-broker* || $comm == dbus-daemon ]]; then
            unsafe+=("${unit:-$comm}"); raise 2
        elif [[ $unit == *.service ]]; then
            services[$unit]+="$comm"$'\n'; raise 1
        else
            other+=("$comm($pid${cg:+ in $cg})"); other_short+=("$comm($pid)"); raise 1
        fi
    done

    [[ -n $pid1 ]] && reasons+=("PID 1 ($pid1) maps deleted files (systemctl daemon-reexec alone would also fix this one)")
    (( ${#unsafe[@]} )) && reasons+=("D-Bus / display manager run deleted code: $(summarize "${unsafe[@]}")")
    (( ${#core[@]} )) && reasons+=("desktop session runs deleted code: $(summarize "${core[@]}")")

    local svc_list=() usvc_list=() s cl=()
    (( ${#services[@]} )) && mapfile -t svc_list < <(printf '%s\n' "${!services[@]}" | sort)
    (( ${#user_services[@]} )) && mapfile -t usvc_list < <(printf '%s\n' "${!user_services[@]}" | sort)
    if (( level == 1 )); then
        for s in "${svc_list[@]}"; do
            mapfile -t cl < <(printf '%s' "${services[$s]}")
            reasons+=("service $s runs deleted code ($(summarize "${cl[@]}"))")
        done
        for s in "${usvc_list[@]}"; do
            mapfile -t cl < <(printf '%s' "${user_services[$s]}")
            reasons+=("user service $s runs deleted code ($(summarize "${cl[@]}"))")
        done
        (( ${#apps[@]} )) && reasons+=("apps run deleted code (close and reopen them): $(summarize "${apps[@]}")")
    else
        # Covered by the soft-reboot/reboot anyway: one line is enough.
        (( ${#svc_list[@]} )) && reasons+=("${#svc_list[@]} system service(s) run deleted code too: $(summarize "${svc_list[@]}")")
        (( ${#usvc_list[@]} + ${#apps[@]} )) &&
            reasons+=("user services/apps run deleted code too: $(summarize "${usvc_list[@]}" "${apps[@]}")")
    fi
    (( ${#other[@]} )) && reasons+=("other processes run deleted code (restart them by hand): $(summarize "${other[@]}")")
    (( ignored )) && notes+=("ignored $ignored process(es) with their own /usr (Flatpak, Steam runtime, containers)")

    # Which packages own the deleted files' paths now (the ones that replaced them).
    # A version bump renames libraries, so also try the path without trailing .N parts
    # (libfoo.so.1.11.2 -> libfoo.so.1 -> libfoo.so).
    local owners=() unowned=0
    if (( verbose && ${#used_files[@]} )); then
        local db_files=("$DBPATH"/local/*/files)
        if (( ${#db_files[@]} )); then
            local -A found=()
            local exact=() fallback=() chosen=() q c
            for path in "${!used_files[@]}"; do exact+=("${path#/}"); done
            while IFS= read -r q; do found[$q]=1; done < <(
                printf '%s\n' "${exact[@]}" | grep -hxF -f /dev/stdin "${db_files[@]}" 2>/dev/null)
            for q in "${exact[@]}"; do
                if [[ -v found[$q] ]]; then chosen+=("$q"); continue; fi
                while [[ $q =~ ^(.*\.so[^/]*)\.[0-9]+$ ]]; do q=${BASH_REMATCH[1]}; fallback+=("$q"); done
            done
            if (( ${#fallback[@]} )); then
                while IFS= read -r q; do found[$q]=1; done < <(
                    printf '%s\n' "${fallback[@]}" | grep -hxF -f /dev/stdin "${db_files[@]}" 2>/dev/null)
            fi
            # Unmatched paths: keep the longest shortened candidate that has an owner.
            for q in "${exact[@]}"; do
                [[ -v found[$q] ]] && continue
                c=$q
                while [[ ! -v found[$c] && $c =~ ^(.*\.so[^/]*)\.[0-9]+$ ]]; do c=${BASH_REMATCH[1]}; done
                if [[ -v found[$c] ]]; then chosen+=("$c"); else unowned=$(( unowned + 1 )); fi
            done
            if (( ${#chosen[@]} )); then
                mapfile -t owners < <(printf '%s\n' "${chosen[@]}" | grep -lxF -f /dev/stdin "${db_files[@]}" 2>/dev/null |
                                      sed -E 's|/files$||; s|.*/||; s|-[^-]+-[^-]+$||' | sort -u)
            fi
        fi
    fi

    (( ${#other_kernels[@]} )) && notes+=("kernel not running, nothing to do until booted: ${other_kernels[*]}")
    (( ${#initrd_pkgs[@]} && level < 3 )) &&
        notes+=("initrd/UKI or boot loader contents changed (${initrd_pkgs[*]}): takes effect on next full boot (soft-reboot keeps the running kernel and initrd)")

    # ---- Report ----------------------------------------------------------------------
    case $level in
        3) echo "==> Reboot advice: reboot" ;;
        1|2) echo "==> Reboot advice: soft-reboot" ;;
        0) echo "==> Reboot advice: nothing to do" ;;
    esac
    (( verbose )) || return 0
    local r
    for r in "${reasons[@]}"; do echo "  - $r"; done
    if (( level == 1 )); then
        # Only services/apps: restarting them is enough. Full unit lists (copy-pasteable), capped app lists.
        local todo=()
        (( ${#svc_list[@]} )) && todo+=("$(restart_cmd "systemctl restart" "${svc_list[@]}")")
        (( ${#usvc_list[@]} )) && todo+=("$(restart_cmd "systemctl --user restart" "${usvc_list[@]}") (as your user)")
        (( ${#apps[@]} )) && todo+=("reopen apps: $(summarize "${apps[@]}")")
        (( ${#other_short[@]} )) && todo+=("restart by hand: $(summarize "${other_short[@]}")")
        local item
        for item in "${todo[@]}"; do echo "  Instead of a soft-reboot: $item"; done
    fi
    if (( ${#owners[@]} || unowned )); then
        local o="${owners[*]}"
        (( unowned )) && o+="${o:+ }(+$unowned deleted file(s) with no current owner)"
        echo "  Packages behind the deleted files: $o"
    fi
    for r in "${notes[@]}"; do echo "  Note: $r"; done
    if (( EUID != 0 )) && [[ -z ${PRA_PROC:-} ]]; then
        echo "  Note: not root, only your own processes were scanned"
    fi
    return 0
}

main "$@" || true
exit 0
REBOOT_ADVICE
}

write_finish_command() {
  write_file /usr/local/bin/arch-install-finish 755 <<'FINISH'
#!/usr/bin/env bash
#
# arch-install-finish: the part of the installation that can't be done from the USB stick.
# Run it with sudo after the first boot, and again after each reboot it asks for, until it says
# that nothing is left to do. It looks at the current state every time, so repeating it is safe.
#
#   1. Enroll the Secure Boot keys (the firmware must be in Setup Mode).
#   2. With Secure Boot on: unlock the disk with TPM2 + PIN, and pin the volume key.

set -Eeuo pipefail

readonly CMDLINE=/etc/cmdline.d/10-root.conf
readonly PCR_KEY=/etc/systemd/tpm2-pcr-public-key.pem
readonly MEASURE_LOG=/run/log/systemd/tpm2-measure.log
readonly EFIVARS=/sys/firmware/efi/efivars
readonly EFI_GLOBAL=8be4df61-93ca-11d2-aa0d-00e098032b8c

say() { printf '\e[1;34m==>\e[0m %s\n' "$*"; }
die() {
  printf '\e[1;31mError:\e[0m %s\n' "$*" >&2
  exit 1
}

ask_yes() {
  local reply
  while true; do
    read -r -p "$1 [Y/n] " reply || die "No answer: the terminal was closed."
    case ${reply:-y} in
      [yY] | [yY][eE][sS]) return 0 ;;
      [nN] | [nN][oO]) return 1 ;;
    esac
  done
}

# The value of a one-byte EFI variable (after 4 bytes of attributes)
efi_flag() { od -An -tu1 -j4 -N1 "$EFIVARS/$1-$EFI_GLOBAL" 2>/dev/null | tr -d ' '; }

# Is our platform key the one in the firmware?
keys_enrolled() {
  local ours firmware
  [[ -e $EFIVARS/PK-$EFI_GLOBAL ]] || return 1
  ours=$(openssl x509 -in /var/lib/sbctl/keys/PK/PK.pem -outform der | od -An -v -tx1 | tr -d ' \n')
  firmware=$(od -An -v -tx1 "$EFIVARS/PK-$EFI_GLOBAL" | tr -d ' \n')
  [[ $ours && $firmware == *"$ours"* ]]
}

enroll_keys() {
  local var options=(-m)
  # sbctl can only keep the factory certificates if the firmware lists them
  if [[ -e $EFIVARS/dbDefault-$EFI_GLOBAL && -e $EFIVARS/KEKDefault-$EFI_GLOBAL ]]; then options+=(-f); fi
  # Where only the platform key was cleared, the old databases exist and Linux write-protects them
  for var in "$EFIVARS"/{PK,KEK,db}-*; do
    if [[ -e $var ]]; then chattr -i "$var"; fi
  done
  if ! sbctl enroll-keys "${options[@]}"; then
    [[ ${#options[@]} == 2 ]] || return 1
    say "Trying again without the vendor's certificates, which this firmware doesn't list correctly"
    sbctl enroll-keys -m
  fi
}

# sbctl verify succeeds even when a file isn't signed
check_signatures() {
  local report
  report=$(sbctl verify 2>&1) || die "sbctl verify failed: $report"
  printf '%s\n' "$report"
  if grep -E 'not signed|does not exist|failed' <<<"$report" >/dev/null; then
    die "Not every boot file is signed. Run: sbctl sign-all"
  fi
}

offer_firmware_setup() {
  if ask_yes "Reboot into the firmware setup now?"; then
    systemctl reboot --firmware-setup
  fi
  exit 0
}

secure_boot() {
  if [[ $(efi_flag SetupMode) == 1 ]]; then
    say "The firmware is in Setup Mode, so your Secure Boot keys can be enrolled."
    echo "Microsoft's certificates are kept, and the vendor's if the firmware lists them."
    ask_yes "Enroll the keys?" || exit 0
    enroll_keys
    say "Keys enrolled. Turn Secure Boot on in the firmware setup (some boards do it on their own)."
    echo "Then boot this system and run arch-install-finish again."
    offer_firmware_setup
  fi
  if [[ $(efi_flag SecureBoot) != 1 ]]; then
    if keys_enrolled; then
      say "Your keys are enrolled, but Secure Boot is off. Turn it on in the firmware setup."
    else
      say "Your keys aren't enrolled. Put the firmware in Setup Mode: in its Secure Boot settings,"
      echo "delete or clear the keys (the option may be called \"Reset to Setup Mode\")."
    fi
    echo "Then boot this system and run arch-install-finish again."
    offer_firmware_setup
  fi
}

ukis_have_pcr_signature() {
  local uki sections
  for uki in /efi/EFI/Linux/*.efi; do
    sections=$(ukify inspect "$uki") || return 1
    grep -q '^\.pcrsig' <<<"$sections" || return 1
  done
}

# The digest of the volume key that systemd-cryptsetup measured during this boot
measured_volume_key() {
  [[ -r $MEASURE_LOG ]] || return 0
  tr -d '\036' <"$MEASURE_LOG" | jq -r --arg name "cryptsetup:$1:$2" '
    select(.content.eventType == "volume-key" and .content.string == $name)
    | .digests[] | select(.hashAlg == "sha256") | .digest' | tail -n 1
}

main() {
  local name uuid device digest changed=""
  ((EUID == 0)) || die "Run it as root: sudo arch-install-finish"
  case ${1:-} in # used by install.sh
    --enroll-only) enroll_keys; return ;;
    --check-only) check_signatures; return ;;
  esac

  secure_boot
  say "Secure Boot is on, with your keys."

  if [[ $(cat /sys/class/tpm/tpm0/tpm_version_major 2>/dev/null) != 2 ]]; then
    say "This machine has no TPM2 (or it is off in the firmware): the passphrase stays the only way"
    echo "to unlock the disk."
    check_signatures
    say "Nothing left to do."
    return
  fi

  IFS='= ' read -r _ uuid name < <(grep '^rd\.luks\.name=' "$CMDLINE")
  device=/dev/disk/by-uuid/$uuid
  [[ $name && -b $device ]] || die "Can't find the encrypted partition named in $CMDLINE."

  if ! systemd-cryptenroll "$device" | grep -w tpm2 >/dev/null; then
    # The TPM2 policy accepts any UKI with a PCR signature: without one, the next boot can't unlock.
    if ! ukis_have_pcr_signature; then
      say "Rebuilding the UKIs, some have no PCR signature"
      mkinitcpio -P
      ukis_have_pcr_signature || die "The UKIs still have no .pcrsig section. Check /etc/kernel/uki.conf."
    fi
    say "Unlocking the disk with the TPM2. Type your disk passphrase, and then a new PIN twice."
    echo "Use only unaccented letters and digits in the PIN. The passphrase keeps working as a fallback."
    systemd-cryptenroll --wipe-slot=tpm2 --tpm2-device=auto --tpm2-pcrs=7 \
      --tpm2-public-key="$PCR_KEY" --tpm2-public-key-pcrs=11 \
      --tpm2-public-key-policyref=initrd --tpm2-with-pin=yes "$device"
    changed=1
  fi

  if ! grep -q '^rd\.luks\.options=.*fixate-volume-key=' "$CMDLINE"; then
    say "Pinning the volume key, so that a replaced disk isn't accepted"
    digest=$(measured_volume_key "$name" "$uuid")
    [[ $digest =~ ^[0-9a-f]{64}$ ]] || die "No volume key measurement for this boot in $MEASURE_LOG."
    sed -i "/^rd\.luks\.options=/ s/\$/,fixate-volume-key=$digest/" "$CMDLINE"
    mkinitcpio -P
    changed=1
  fi

  check_signatures
  if [[ $changed ]]; then
    say "Done. Reboot and unlock the disk with the PIN, then run arch-install-finish once more."
  else
    say "Nothing left to do."
  fi
}

main "$@"
FINISH
}

# ---------------------------------------------------------------------------------------------
# Installation
# ---------------------------------------------------------------------------------------------

in_target() { arch-chroot "$TARGET" "$@"; }

release_target() {
  # pacman-key leaves an agent running that keeps the filesystem busy
  [[ ! -d $TARGET/etc/pacman.d/gnupg ]] ||
    gpgconf --homedir "$TARGET/etc/pacman.d/gnupg" --kill all 2>/dev/null || true
  if mountpoint -q "$TARGET"; then umount -R "$TARGET"; fi
  if [[ -e /dev/mapper/$MAPPER ]]; then cryptsetup close "$MAPPER"; fi
}

on_exit() {
  local status=$?
  trap - EXIT
  trap '' INT TERM HUP
  set +e
  [[ -z $TTY_STATE ]] || stty "$TTY_STATE"
  if ((status != 0)); then
    printf '\n\e[1;31mStopped at:\e[0m %s\n' "$STEP" >&2
    if [[ $DISK_TOUCHED ]]; then
      release_target
      echo "$DISK was erased and the system on it is incomplete. Run the installer again to start over." >&2
    else
      echo "No disk was changed." >&2
    fi
  fi
  [[ -z ${WORK:-} ]] || rm -rf -- "$WORK"
  exit "$status"
}

preflight() {
  local server_date offset
  step "Checking this machine"
  ((EUID == 0)) || die "Run it as root, from the Arch installation medium."
  [[ $(uname -m) == x86_64 ]] || die "Only x86_64 is supported."
  if [[ ! -d /run/archiso ]] || ! grep -q archisobasedir= /proc/cmdline; then
    die "This isn't the Arch installation medium. Boot the official ISO and run it there."
  fi
  [[ $(read_file /sys/firmware/efi/fw_platform_size) == 64 ]] ||
    die "Not booted in 64-bit UEFI mode. Turn off CSM/legacy boot in the firmware and try again."
  ! mountpoint -q "$TARGET" || die "$TARGET is in use. Run: umount -R $TARGET"
  [[ ! -e /dev/mapper/$MAPPER ]] || die "/dev/mapper/$MAPPER is open. Run: cryptsetup close $MAPPER"

  # Plain HTTP, because a wrong clock would break the certificate check
  server_date=$(curl -fsSI --max-time 15 http://ping.archlinux.org/nm-check.txt |
    sed -n 's/^[Dd]ate: *//p' | tr -d '\r') ||
    die "No network. Use a cable, or iwctl for Wi-Fi, and try again."
  offset=$(($(date +%s) - $(date -d "$server_date" +%s)))
  if ((offset < -300 || offset > 300)); then
    info "The clock is off by $offset s. Waiting for the time server..."
    timedatectl set-ntp true
    for _ in {1..60}; do
      [[ $(timedatectl show -P NTPSynchronized) != yes ]] || break
      sleep 1
    done
    [[ $(timedatectl show -P NTPSynchronized) == yes ]] ||
      die "The clock is wrong and no time server answers. Set it with: timedatectl set-time"
  fi
  if has_nvidia; then
    warn "NVIDIA GPU: only the free driver (nouveau) is installed, so expect less performance."
    info "The proprietary modules aren't signed for the kernel lockdown that this system uses."
  fi
}

choose_disk() {
  local disks i
  mapfile -t disks < <(candidate_disks)
  ((${#disks[@]})) || die "No disk of more than $((MIN_SYSTEM_GIB + 1)) GiB found (the live medium doesn't count)."
  echo "Disks:"
  for i in "${!disks[@]}"; do
    echo
    info "$((i + 1))) ${disks[i]}  $(lsblk -dnro SIZE "${disks[i]}")  $(lsblk -dno MODEL,TRAN "${disks[i]}")"
    lsblk -no NAME,SIZE,FSTYPE,LABEL,PARTTYPENAME "${disks[i]}" | tail -n +2 | sed 's/^/       /'
    if [[ $(lsblk -nro NAME "${disks[i]}" | wc -l) == 1 ]]; then info "     (no partitions)"; fi
  done
  echo
  DISK_CHOICES=("${disks[@]}")
  ask i "Disk to erase (number)" "" valid_disk_number
  DISK=${disks[i - 1]}
}

valid_disk_number() {
  if [[ ! $1 =~ ^[1-9][0-9]?$ ]] || (($1 > ${#DISK_CHOICES[@]})); then
    info "Type a number from 1 to ${#DISK_CHOICES[@]}."
    return 1
  fi
  if disk_in_use "${DISK_CHOICES[$1 - 1]}"; then
    info "It is in use: unmount it, or stop its LVM, RAID or LUKS volumes, and run this again."
    return 1
  fi
}

ask_questions() {
  local group mirrors card

  step "Questions (nothing is changed until you confirm at the end)"
  ask KEYMAP "Keyboard layout of the console" es valid_keymap
  # From here on, so that the passphrase typed now is the one typed at boot
  loadkeys -q "$KEYMAP" || warn "Could not load the keymap here: check what you type."
  read -r XKB_LAYOUT XKB_VARIANT XKB_OPTIONS < <(xkb_for_keymap "$KEYMAP")
  ask LOCALE "Language (locale)" es_ES.UTF-8 valid_locale
  ask TIMEZONE "Time zone" Europe/Madrid valid_timezone
  ask COUNTRY "Country, for the Wi-Fi rules" ES valid_country
  mirrors=$COUNTRY
  [[ $COUNTRY != ES ]] || mirrors=ES,FR,DE,PT
  ask MIRROR_COUNTRIES "Countries to download packages from" "$mirrors" valid_mirrors

  echo
  ask HOST_NAME "Name of this computer" "" valid_hostname
  ask USER_NAME "User name" "" valid_username
  ask FULL_NAME "Full name (optional)" "" valid_fullname
  ask_secret USER_PASSWORD "Password for $USER_NAME"

  echo
  choose_disk
  ask_secret LUKS_PASSPHRASE "Passphrase to encrypt the disk" valid_passphrase
  ask SWAP_GIB "Swap file size in GiB (half the RAM)" "$(swap_gib)" valid_swap

  echo
  echo "Applications:"
  CHOSEN_GROUPS=()
  for group in "${APP_GROUPS[@]}"; do
    if ask_yes "  ${group^}: ${APP_PACKAGES[$group]}?"; then CHOSEN_GROUPS+=("$group"); fi
  done

  OVERCLOCK=""
  card=$(overclock_card)
  if [[ $card ]]; then
    echo
    echo "This GPU can use the overclock and undervolt of the original system (2550 MHz, -140 mV, 212 W)."
    if [[ $card == same ]]; then
      echo "It was tuned for one specific card of this model: yours may need less undervolt."
      if ask_yes "Apply it at every boot?" y; then OVERCLOCK=1; fi
    else
      echo "-140 mV was tuned for one specific card of ANOTHER model: here it may hang the system."
      if ask_yes "Apply it at every boot?" n; then OVERCLOCK=1; fi
    fi
  fi

  ENROLL_KEYS=""
  if [[ $(od -An -tu1 -j4 -N1 /sys/firmware/efi/efivars/SetupMode-* 2>/dev/null | tr -d ' ') == 1 ]]; then
    echo
    echo "The firmware is in Setup Mode, so new Secure Boot keys can be enrolled at the end."
    if ask_yes "Enroll them (keeping Microsoft's and the vendor's certificates)?"; then ENROLL_KEYS=1; fi
  fi
}

# Fills PACKAGES (explicit) and DEPENDENCIES (installed, but recorded as dependencies).
select_packages() {
  local group driver pack packages available
  available=$(pacman -Slq --config "$PACMAN_CONF")
  mapfile -t packages < <(microcode_packages; firmware_packages; video_packages)
  PACKAGES=("${BASE_PACKAGES[@]}" "${packages[@]}")
  DEPENDENCIES=("${BASE_OPTIONAL[@]}")
  mapfile -t packages < <(vulkan_drivers)
  for driver in "${packages[@]}"; do PACKAGES+=("vulkan-$driver"); done

  pack=$(language_pack firefox-i18n "$LOCALE" <<<"$available")
  [[ -z $pack ]] || PACKAGES+=("$pack")
  for group in "${CHOSEN_GROUPS[@]}"; do
    read -r -a packages <<<"${APP_PACKAGES[$group]}"
    PACKAGES+=("${packages[@]}")
    case $group in
      games)
        DEPENDENCIES+=(ntsync-autoload)
        mapfile -t packages < <(vulkan_drivers)
        for driver in "${packages[@]}"; do DEPENDENCIES+=("lib32-vulkan-$driver"); done
        ;;
      office)
        pack=$(language_pack libreoffice-fresh "$LOCALE" <<<"$available")
        [[ -z $pack ]] || PACKAGES+=("$pack")
        ;;
      multimedia)
        # Text recognition in screenshots. Without a choice, pacman installs Afrikaans.
        pack=tesseract-data-$(sed -n 's/^lang_term *"\(.*\)"/\1/p' "/usr/share/i18n/locales/${LOCALE%.UTF-8}")
        grep -qxF -- "$pack" <<<"$available" || pack=tesseract-data-eng
        DEPENDENCIES+=("$pack")
        ;;
    esac
  done
}

confirm() {
  local typed
  step "Summary"
  info "Keyboard, language:   $KEYMAP (desktop: $XKB_LAYOUT), $LOCALE"
  info "Time zone, country:   $TIMEZONE, $COUNTRY (mirrors: $MIRROR_COUNTRIES)"
  info "Computer and user:    $HOST_NAME, $USER_NAME${FULL_NAME:+ ($FULL_NAME)}"
  info "Hardware:             $(is_laptop && echo laptop || echo desktop), $(microcode_packages), Vulkan: $(vulkan_drivers | paste -sd' ')"
  info "Firmware:             $(firmware_packages 2>/dev/null | paste -sd' ')"
  info "Applications:         ${CHOSEN_GROUPS[*]:-none}"
  info "GPU overclock:        $([[ $OVERCLOCK ]] && echo yes || echo no)"
  info "Secure Boot keys:     $([[ $ENROLL_KEYS ]] && echo "enroll now" || echo "later, with arch-install-finish")"
  info "Disk layout:          1 GiB ESP + encrypted btrfs with a $SWAP_GIB GiB swap file"
  echo
  printf '\e[1;31mEVERYTHING ON THIS DISK WILL BE ERASED:\e[0m\n'
  lsblk -o NAME,SIZE,FSTYPE,LABEL,MODEL "$DISK"
  echo
  read -r -p "Type the name of the disk (${DISK#/dev/}) to erase it and install: " typed ||
    die "No answer: the terminal was closed."
  [[ $typed == "${DISK#/dev/}" ]] || die "That isn't the name of the disk."
}

prepare_live_system() {
  step "Preparing the live system"
  install -m 644 "$WORK/mirrorlist" /etc/pacman.d/mirrorlist
  systemctl start pacman-init.service # waits until the keyring is ready
  pacman -Sy --noconfirm --needed --config "$PACMAN_CONF" archlinux-keyring
}

partition_disk() {
  local esp luks flags
  step "Partitioning $DISK"
  DISK_TOUCHED=1
  wipefs -af "$DISK"
  sgdisk --zap-all "$DISK"
  # Aligned ends, because the encrypted partition has to be a multiple of its 4 KiB sectors
  sgdisk --align-end --new=1:0:+1G --typecode=1:ef00 --change-name=1:EFI \
    --new=2:0:0 --typecode=2:8309 --change-name=2:archlinux "$DISK"
  udevadm settle
  esp=$(partition_path "$DISK" 1)
  luks=$(partition_path "$DISK" 2)
  [[ -b $esp && -b $luks ]] || die "The new partitions don't show up."
  wipefs -af "$esp" "$luks"

  step "Encrypting the disk"
  printf '%s' "$LUKS_PASSPHRASE" | cryptsetup luksFormat --batch-mode --type luks2 --pbkdf argon2id \
    --sector-size 4096 --key-file - "$luks"
  # --persistent stores the flags in the header. Unlocking also proves that the passphrase works.
  flags=(--allow-discards --perf-no_read_workqueue --perf-no_write_workqueue)
  printf '%s' "$LUKS_PASSPHRASE" | cryptsetup open "${flags[@]}" --persistent --key-file - "$luks" "$MAPPER"
  LUKS_PASSPHRASE=""
  LUKS_UUID=$(cryptsetup luksUUID "$luks")

  step "Creating the filesystems"
  mkfs.fat -F 32 -n EFI "$esp"
  mkfs.btrfs -q "/dev/mapper/$MAPPER"
  udevadm settle
  ROOT_UUID=$(blkid -s UUID -o value "/dev/mapper/$MAPPER")
  ESP_UUID=$(blkid -s UUID -o value "$esp")
  mount_target "$esp"
}

# subvolume:mount point, parents first
SUBVOLUMES=(@:/ @home:/home @homeSnapshots:/home/.snapshots @cache:/var/cache @log:/var/log
  @snapshots:/.snapshots)

mount_target() {
  local entry volume=/dev/mapper/$MAPPER options=noatime,compress=zstd:1
  mount "$volume" "$TARGET"
  for entry in "${SUBVOLUMES[@]}" @swap:; do
    btrfs subvolume create "$TARGET/${entry%%:*}"
  done
  umount "$TARGET"
  for entry in "${SUBVOLUMES[@]}"; do
    mount --mkdir -o "$options,subvol=/${entry%%:*}" "$volume" "$TARGET${entry#*:}"
  done
  mount --mkdir -o noatime,subvol=/@swap "$volume" "$TARGET/swap"
  mount --mkdir -o nosuid,nodev,noexec,fmask=0177,dmask=0077 "$1" "$TARGET/efi"
  btrfs filesystem mkswapfile --size "${SWAP_GIB}g" --uuid clear "$TARGET/swap/swapfile"
}

install_bootstrap() {
  local kernel
  step "Installing the base system"
  pacstrap -K -C "$PACMAN_CONF" "$TARGET" "${BOOTSTRAP_PACKAGES[@]}"

  step "Preparing the boot"
  write_boot_config
  write_fstab
  echo "$HOST_NAME" >"$TARGET/etc/hostname"
  echo "LANG=$LOCALE" >"$TARGET/etc/locale.conf"
  ln -sf "/usr/share/zoneinfo/$TIMEZONE" "$TARGET/etc/localtime"
  set_line /etc/locale.gen 's/^#\(en_US\.UTF-8 UTF-8\) *$/\1/' 'en_US.UTF-8 UTF-8'
  set_line /etc/locale.gen "s/^#\(${LOCALE/./\\.} UTF-8\) *\$/\1/" "$LOCALE UTF-8"
  in_target locale-gen
  in_target hwclock --systohc

  # Both sets of keys must exist before a kernel is installed: each UKI is signed when it is built
  in_target sbctl create-keys
  in_target ukify genkey --config=/etc/kernel/uki.conf
  chmod 600 "$TARGET/etc/systemd/tpm2-pcr-private-key.pem"
  # The firmware also starts EFI/BOOT/BOOTX64.EFI if it doesn't accept the new boot entry
  in_target bootctl --esp-path=/efi --variables=yes --graceful install
  printf 'default @saved\ntimeout 0\nconsole-mode max\neditor no\n' >"$TARGET/efi/loader/loader.conf"
  in_target sbctl sign -s /efi/EFI/systemd/systemd-bootx64.efi
  in_target sbctl sign -s /efi/EFI/BOOT/BOOTX64.EFI
  # The mkinitcpio hook signs each UKI without adding it to sbctl's list, which rotate-keys and
  # sign-all use, and sbctl doesn't add a file that is already signed: add placeholders beforehand.
  mkdir -p "$TARGET/efi/EFI/Linux"
  for kernel in "${KERNELS[@]}"; do
    cp "$TARGET/usr/lib/systemd/boot/efi/systemd-bootx64.efi" "$TARGET/efi/EFI/Linux/arch-$kernel.efi"
    in_target sbctl sign -s "/efi/EFI/Linux/arch-$kernel.efi"
  done
}

install_packages() {
  step "Installing the packages (${#PACKAGES[@]} and their dependencies)"
  pacstrap -C "$PACMAN_CONF" "$TARGET" "${PACKAGES[@]}" "${DEPENDENCIES[@]}"
  in_target pacman -D --quiet --asdeps "${DEPENDENCIES[@]}"
}

configure_system() {
  step "Configuring the system"
  write_sysctl
  write_systemd_config
  write_link_files
  write_device_config
  write_desktop_config
  write_pacman_config
  write_service_config
  write_reboot_advice
  write_finish_command
  if [[ $OVERCLOCK ]]; then
    write_overclock
    in_target systemctl enable amdgpu-oc.service
  fi

  in_target systemctl enable NetworkManager.service bluetooth.service cups.socket firewalld.service \
    gdm.service systemd-oomd.service systemd-resolved.service systemd-timesyncd.service \
    tuned.service btrfs-scrub@-.timer fstrim.timer paccache.timer reflector.timer
  in_target systemctl disable NetworkManager-wait-online.service # NetworkManager.service enables it

  in_target useradd -m -G wheel -s /bin/bash -c "$FULL_NAME" "$USER_NAME"
  printf '%s:%s\n' "$USER_NAME" "$USER_PASSWORD" | in_target chpasswd
  USER_PASSWORD=""
}

check_boot_files() {
  local kernel uki sections
  step "Checking the boot files"
  for kernel in "${KERNELS[@]}"; do
    uki=/efi/EFI/Linux/arch-$kernel.efi
    sections=$(in_target ukify inspect "$uki")
    grep -q '^\.pcrsig' <<<"$sections" ||
      die "$uki was not built, or has no PCR signature. Look for mkinitcpio errors above."
  done
  in_target sbctl sign -s -o /usr/lib/fwupd/efi/fwupdx64.efi.signed /usr/lib/fwupd/efi/fwupdx64.efi
  in_target arch-install-finish --check-only
}

enroll_keys() {
  step "Enrolling the Secure Boot keys"
  if ! in_target arch-install-finish --enroll-only; then
    warn "The firmware didn't accept the keys. arch-install-finish will try again."
  fi
}

show_next_steps() {
  printf '\n\e[1;32mInstalled.\e[0m Next steps:\n'
  cat <<EOF

  1. Remove the installation medium and restart:  reboot
  2. Unlock the disk with the passphrase and log in as $USER_NAME.
  3. Finish Secure Boot and the TPM2 unlock:      sudo arch-install-finish
     Run it again after each reboot it asks for, until it says that nothing is left to do.
  4. Bring your own configuration:                chezmoi init --apply <your dotfiles repository>

The root account has no password: use sudo.
EOF
}

main() {
  set -Eeuo pipefail
  trap on_exit EXIT
  trap 'exit 130' INT
  trap 'exit 143' TERM HUP
  TTY_STATE=$(stty -g)
  WORK=$(mktemp -d)
  PACMAN_CONF=$WORK/pacman.conf
  REFLECTOR_OPTIONS=(--protocol https --age 12 --latest 20 --sort rate --number 10)

  preflight
  # The live configuration plus multilib, for Steam
  sed '/^#\[multilib\]$/,/^#Include/ s/^#//' /etc/pacman.conf >"$PACMAN_CONF"
  grep -qxF '[multilib]' "$PACMAN_CONF" || die "Unexpected /etc/pacman.conf in the live system."

  ask_questions
  confirm

  prepare_live_system
  select_packages
  partition_disk
  install_bootstrap
  install_packages
  configure_system
  check_boot_files
  if [[ $ENROLL_KEYS ]]; then enroll_keys; fi

  step "Closing the new system"
  ln -sf /run/systemd/resolve/stub-resolv.conf "$TARGET/etc/resolv.conf"
  release_target
  show_next_steps
  exit 0
}

# Under curl | bash there is no BASH_SOURCE. The tests source this file, which runs nothing.
if [[ ${BASH_SOURCE[0]:-$0} == "$0" ]]; then main "$@" </dev/tty; fi
