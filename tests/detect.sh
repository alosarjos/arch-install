#!/usr/bin/env bash
# Detection tests: runs the functions of install.sh against fake /sys and /proc trees.
# With --host, also against this machine, which must be the original PC (its hardware IDs are public).
# Usage: detect.sh [--host]
set -uo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
# shellcheck source=../install.sh
source "$here/../install.sh"
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
failures=0 checks=0

check() { # check NAME WANT COMMAND...
  local name=$1 want=$2 got
  shift 2
  got=$("$@" 2>/dev/null | paste -sd' ')
  checks=$((checks + 1))
  if [[ $got == "$want" ]]; then
    echo "ok: $name = ${got:-(nothing)}"
  else
    echo "FAIL: $name: got '$got', want '$want'"
    failures=$((failures + 1))
  fi
}
yes_no() { if "$@"; then echo yes; else echo no; fi; }

machine() { # machine NAME VENDOR MEM_KIB CHASSIS: starts an empty fake machine
  echo "--- $1"
  SYS=$work/$1/sys PROC=$work/$1/proc n=0
  mkdir -p "$SYS"/{bus/pci/devices,bus/usb/devices,bus/acpi/devices,class/net,class/dmi/id} "$PROC"
  printf 'processor\t: 0\nvendor_id\t: %s\n' "$2" >"$PROC/cpuinfo"
  printf 'MemTotal:       %s kB\nMemFree: 1 kB\n' "$3" >"$PROC/meminfo"
  echo "$4" >"$SYS/class/dmi/id/chassis_type"
}
pci() { # pci VENDOR:DEVICE CLASS DRIVER [SUBSYSTEM]: sets $dev
  n=$((n + 1))
  dev=$SYS/bus/pci/devices/0000:$(printf %02x $n):00.0
  mkdir -p "$dev" "$SYS/bus/pci/drivers/$3"
  echo "0x${1%:*}" >"$dev/vendor"
  echo "0x${1#*:}" >"$dev/device"
  echo "0x$2" >"$dev/class"
  local subsystem=${4:-0000:0000}
  echo "0x${subsystem%:*}" >"$dev/subsystem_vendor"
  echo "0x${subsystem#*:}" >"$dev/subsystem_device"
  [[ $3 == none ]] || ln -s "$SYS/bus/pci/drivers/$3" "$dev/driver"
  ln -sfn "$SYS/bus/pci" "$dev/subsystem"
}
net() { # net NAME MAC SPEED [wireless]: network interface of the last pci device
  mkdir -p "$SYS/class/net/$1"
  ln -s "$dev" "$SYS/class/net/$1/device"
  echo 1 >"$SYS/class/net/$1/type"
  echo "$2" >"$SYS/class/net/$1/address"
  echo "$3" >"$SYS/class/net/$1/speed"
  [[ -z ${4:-} ]] || mkdir "$SYS/class/net/$1/wireless"
}
usb_net() { # usb_net NAME DRIVER
  local device=$SYS/devices/usb-$1
  mkdir -p "$device" "$SYS/class/net/$1" "$SYS/bus/usb/drivers/$2"
  ln -s "$SYS/bus/usb" "$device/subsystem"
  ln -s "$SYS/bus/usb/drivers/$2" "$device/driver"
  ln -s "$device" "$SYS/class/net/$1/device"
  echo 1 >"$SYS/class/net/$1/type"
}
bluetooth() { # bluetooth USB_VENDOR
  mkdir -p "$SYS/bus/usb/devices/1-4" "$SYS/bus/usb/devices/1-4:1.0"
  echo "$1" >"$SYS/bus/usb/devices/1-4/idVendor"
  echo e0 >"$SYS/bus/usb/devices/1-4:1.0/bInterfaceClass"
  echo 01 >"$SYS/bus/usb/devices/1-4:1.0/bInterfaceSubClass"
}

if [[ ${1:-} == --host ]]; then
  echo "--- this machine"
  check microcode amd-ucode microcode_packages
  check vulkan radeon vulkan_drivers
  check video "" video_packages
  check firmware "linux-firmware-amdgpu linux-firmware-mediatek" firmware_packages
  check swap 16 swap_gib
  check watermark 125 watermark_scale_factor
  check laptop no yes_no is_laptop
  check overclock same overclock_card
  check watchdog sp5100_tco watchdog_module
  check "TCP buffer" 33554432 tcp_buffer_max
  check "wired cards" "0x8086:0x15f3" eval "wired_cards | cut -d' ' -f3"
fi

machine intel-laptop GenuineIntel 16043212 10
pci 8086:a7a0 030000 i915
pci 8086:51f1 028000 iwlwifi
net wlp0s20f3 02:00:00:00:00:01 -1 wireless
pci 8086:51ca 040100 sof-audio-pci-intel-tgl
pci 8086:0dc6 020000 igb
net enp1s0 02:00:00:00:00:02 1000
pci 144d:a80a 010802 nvme
bluetooth 8087
check microcode intel-ucode microcode_packages
check vulkan intel vulkan_drivers
check video "intel-media-driver vpl-gpu-rt" video_packages
check firmware "linux-firmware-intel sof-firmware" firmware_packages
check swap 8 swap_gib
check laptop yes yes_no is_laptop
check watchdog iTCO_wdt watchdog_module
check overclock "" overclock_card
check "wired cards" "enp1s0 02:00:00:00:00:02 0x8086:0x0dc6 1000" wired_cards
check "TCP buffer" 33554432 tcp_buffer_max

machine old-intel-laptop GenuineIntel 7969177 9
pci 8086:0166 030000 i915
pci 168c:0032 028000 ath9k
net wlp2s0 02:00:00:00:00:03 -1 wireless
bluetooth 0cf3
check video libva-intel-driver video_packages
check firmware "linux-firmware-atheros linux-firmware-intel" firmware_packages
check swap 4 swap_gib
check "TCP buffer" "" tcp_buffer_max

machine amd-laptop AuthenticAMD 31976380 10
pci 1002:15bf 030000 amdgpu
pci 14c3:0616 028000 mt7921e
net wlp1s0 02:00:00:00:00:04 -1 wireless
pci 1022:15e2 048000 snd_pci_ps
pci 1022:1502 118000 none
bluetooth 0e8d
mkdir "$SYS/bus/acpi/devices/CSC3551:00"
check microcode amd-ucode microcode_packages
check vulkan radeon vulkan_drivers
check firmware "linux-firmware-amd linux-firmware-amdgpu linux-firmware-cirrus linux-firmware-mediatek sof-firmware" firmware_packages
check laptop yes yes_no is_laptop
check "wired cards" "" wired_cards
check "TCP buffer" "" tcp_buffer_max

machine other-7800xt AuthenticAMD 65700000 3
pci 1002:747e 030000 amdgpu 1eae:7801
pci 10ec:8125 020000 r8169
net enp5s0 02:00:00:00:00:05 2500
check overclock other overclock_card
check firmware "linux-firmware-amdgpu linux-firmware-realtek" firmware_packages
check watermark 100 watermark_scale_factor
check swap 32 swap_gib

machine nvidia GenuineIntel 32000000 3
pci 10de:2684 030000 nouveau
pci 1d6a:14c0 020000 atlantic
net enp6s0 02:00:00:00:00:06 10000
check nvidia yes yes_no has_nvidia
check vulkan nouveau vulkan_drivers
check firmware linux-firmware-nvidia firmware_packages
check "TCP buffer" 67108864 tcp_buffer_max

machine hybrid-laptop GenuineIntel 32000000 10
pci 8086:46a6 030000 i915
pci 10de:25a2 030200 nouveau
check vulkan "intel nouveau" vulkan_drivers
check firmware "linux-firmware-intel linux-firmware-nvidia" firmware_packages

machine unknown AuthenticAMD 16043212 3
pci 1002:164e 030000 amdgpu
pci dead:beef 028000 none
check firmware "linux-firmware linux-firmware-amdgpu" firmware_packages
check nvidia no yes_no has_nvidia

machine usb-adapters AuthenticAMD 16043212 3
usb_net wlan0 rtw88_8822bu
usb_net eth0 cdc_ncm
check firmware linux-firmware-realtek firmware_packages
check vulkan swrast vulkan_drivers
usb_net wlan1 mystery_wifi
check "firmware with an unknown driver" "linux-firmware linux-firmware-realtek" firmware_packages

machine unbound-gpu AuthenticAMD 16043212 3
pci 1002:6798 030000 none
check firmware "linux-firmware-amdgpu linux-firmware-radeon" firmware_packages

machine vm GenuineIntel 6000000 1
pci 1234:1111 030000 bochs-drm
pci 1af4:1000 020000 virtio-pci
check vulkan swrast vulkan_drivers
check firmware "" firmware_packages
check swap 3 swap_gib

echo "--- language packs"
packs=$'firefox-i18n-es-ar\nfirefox-i18n-es-es\nfirefox-i18n-fr\nfirefox-i18n-en-gb\nfirefox-i18n-pt-br\nfirefox-i18n-pt-pt\nfirefox-i18n-ca\nfirefox-i18n-ca-valencia'
pack() { language_pack firefox-i18n "$1" <<<"$packs"; }
check es_ES firefox-i18n-es-es pack es_ES.UTF-8
check es_CO firefox-i18n-es-es pack es_CO.UTF-8
check fr_BE firefox-i18n-fr pack fr_BE.UTF-8
check pt_BR firefox-i18n-pt-br pack pt_BR.UTF-8
check ca_ES firefox-i18n-ca pack ca_ES.UTF-8
check en_US "" pack en_US.UTF-8
check ja_JP "" pack ja_JP.UTF-8
echo "--- desktop keyboard"
check es "es - -" xkb_for_keymap es
check uk "gb - -" xkb_for_keymap uk
check fr-latin9 "fr latin9 -" xkb_for_keymap fr-latin9
check us-acentos "us intl -" xkb_for_keymap us-acentos
toggle=terminate:ctrl_alt_bksp,grp:shifts_toggle
check ru "us,ru - $toggle,grp_led:scroll" xkb_for_keymap ru
check il "us,il - $toggle" xkb_for_keymap il
check ge "us,ge - $toggle" xkb_for_keymap ge
check sr-cy "us,rs - $toggle" xkb_for_keymap sr-cy
check sr-latin "rs latin -" xkb_for_keymap sr-latin
check bg_pho-utf8 "us,bg ,phonetic $toggle,grp_led:scroll" xkb_for_keymap bg_pho-utf8
echo "--- answers"
accepts() { if "$@" >/dev/null; then echo yes; else echo no; fi; }
for word in "correct horse 2" 'a.b,c-d_e+f=g/h' 'Aa!?@$%&()<>*:;[]{}'; do check "passphrase $word" yes accepts valid_passphrase "$word"; done
for word in short 'with^caret' 'with`tick' 'with~tilde' "with'quote" 'with"quote' 'with#hash' 'with\back' 'with|pipe' 'contraseña'; do
  check "passphrase $word" no accepts valid_passphrase "$word"
done
for word in es_ES.UTF-8 en_US.UTF-8 vi_VN; do check "locale $word" yes accepts valid_locale "$word"; done
for word in vi_VN.UTF-8 es_ES xx_XX.UTF-8 'es_ES.UTF-8 ' 'es_ES@euro'; do check "locale $word" no accepts valid_locale "$word"; done
for word in git Root root 1a gdm; do check "user $word" no accepts valid_username "$word"; done
echo "--- partitions"
check nvme /dev/nvme0n1p2 partition_path /dev/nvme0n1 2
check sata /dev/sda1 partition_path /dev/sda 1

echo "$checks checks, $failures failures"
((failures == 0))
