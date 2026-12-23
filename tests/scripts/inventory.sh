#!/usr/bin/env bash
# Builds ../../data/inventory.txt: every /etc path that isn't exactly what a package ships. Runs as the regular user.
set -u
export LC_ALL=C
data="$(cd "$(dirname "$0")" && pwd)/../../data"
t=$(mktemp -d); trap 'rm -rf "$t"' EXIT
skip='^/etc/(ssl/certs|ca-certificates/extracted|pacman\.d/gnupg)/'

pacman -Qii >"$t/qii" 2>/dev/null &
pacman -Qkk >"$t/qkk" 2>&1 &
find /etc -xdev \( -type f -o -type l \) 2>/dev/null | grep -Ev "$skip" | sort >"$t/all" &
wait
# packaged config files: modified, unreadable or missing
sed -nE 's#^.*[[:space:]](/etc/[^[:space:]]+)[[:space:]]+\[(modified|unreadable|missing)\]$#\1\t\2#p' "$t/qii" | sort -u >"$t/backup"
# other packaged files whose content, type, target or presence differs (UID/GID mismatches are sandbox noise)
grep -E '^warning: [^:]+: /etc/' "$t/qkk" | grep -Ev '(UID|GID|Modification time|Permissions) mismatch' |
  sed -E 's/^warning: [^:]+: (\S+) \((.*)\)$/\1\t\2/' | sort -u >"$t/altered"
pacman -Qqo - <"$t/all" 2>&1 >/dev/null | sed -n 's/^error: No package owns //p' | sed 's/$/\tunowned/' >"$t/unowned"
# files in directories only root can list: from the audit's root dump, minus what has been deleted since
[ -f "$data/root-checks.txt" ] && sed -n '/^### unowned files as root$/,/^exit=/{s#^\(/etc/.*\)$#\1#p}' "$data/root-checks.txt" |
  while IFS= read -r f; do [ -r "$(dirname "$f")" ] || printf '%s\tunowned\n' "$f"; done >>"$t/unowned"
cat "$t/backup" "$t/altered" "$t/unowned" | sort -u >"$data/inventory-kinds.tsv"
cut -f1 "$data/inventory-kinds.tsv" | sort -u >"$data/inventory.txt"
for k in backup altered unowned; do echo "$k: $(cut -f1 "$t/$k" | sort -u | wc -l)"; done
echo "inventory: $(wc -l <"$data/inventory.txt")"
