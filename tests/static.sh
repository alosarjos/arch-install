#!/usr/bin/env bash
# Static checks: shellcheck on install.sh and on the scripts it embeds, and a search for
# identifiers of the original PC. Run it on that PC (it reads its names and addresses to search for
# them). shellcheck runs in the container of the harness:
#   static.sh extract DIR      writes the embedded files to DIR (then: shellcheck DIR/...)
#   static.sh identifiers      searches install.sh
set -euo pipefail

here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
script=$here/../install.sh

extract() {
  # shellcheck source=../install.sh
  source "$script"
  TARGET=$1
  write_overclock
  write_reboot_advice
  write_finish_command
  ls "$TARGET/usr/local/bin"
}

identifiers() {
  local found=0 word file
  local words=("$(</etc/hostname)" "$USER")
  # Full name (each word), network cards, filesystems and machine ID
  read -r -a file <<<"$(getent passwd "$USER" | cut -d: -f5 | tr ',' ' ')"
  words+=("${file[@]}")
  mapfile -t -O "${#words[@]}" words < <(cat /sys/class/net/*/address | grep -v '^00:00:00:00:00:00$')
  mapfile -t -O "${#words[@]}" words < <(grep -ohE '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|[0-9A-F]{4}-[0-9A-F]{4}|[0-9a-f]{64}' /etc/fstab /etc/cmdline.d/*.conf)
  words+=("$(</etc/machine-id)")
  for word in "${words[@]}"; do
    if grep -niF -- "$word" "$script"; then found=1; fi
  done
  echo "searched ${#words[@]} identifiers of this machine"
  # Anything that looks like one: UUID, MAC, hash, private address, e-mail
  if grep -nE '[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}|([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}|\b[0-9a-f]{32,}\b|\b(192\.168|10\.[0-9]+|172\.(1[6-9]|2[0-9]|3[01]))\.[0-9]+|[[:alnum:]._-]+@[[:alnum:]-]+\.(com|org|net|es)\b' "$script" |
    grep -v 8be4df61-93ca-11d2-aa0d-00e098032b8c; then # the EFI global variable GUID is a constant
    found=1
  fi
  ((found == 0)) && echo "identifiers: none"
}

case ${1:-} in
  extract) extract "$2" ;;
  identifiers) identifiers ;;
  *) sed -n '2,8p' "${BASH_SOURCE[0]}"; exit 2 ;;
esac
