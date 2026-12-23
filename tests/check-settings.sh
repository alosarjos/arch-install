#!/bin/bash
# Compares an installed system with expected.tsv, as root in VM A after arch-install-finish.
# Usage: check-settings.sh BASE_URL (serves expected.tsv, inventory.sh and host-explicit.txt)
set -uo pipefail
export LC_ALL=C
dir=$(mktemp -d /var/tmp/settings.XXXXXX)
mkdir -p "$dir/tests/scripts" "$dir/data"
curl -fsS -o "$dir/expected.tsv" "$1/expected.tsv" -o "$dir/tests/scripts/inventory.sh" "$1/inventory.sh" \
  -o "$dir/host-explicit.txt" "$1/host-explicit.txt" || exit 1
bash "$dir/tests/scripts/inventory.sh"
inventory=$dir/data/inventory.txt

# Used by the commands in expected.tsv
luks_device=$(cryptsetup status archlinux | awk '$1 == "device:" { print $2 }')
luks_uuid=$(cryptsetup luksUUID "$luks_device")
export luks_device luks_uuid

failures=0 rows=0
fail() {
  echo "FAIL: $*"
  failures=$((failures + 1))
}
exists() { [[ -e $1 || -L $1 ]]; }

while IFS=$'\t' read -r key _ check _; do
  [[ $key == '#'* ]] && continue
  rows=$((rows + 1))
  case $check in
    hash:*)
      got=$(sed -E '/^[[:space:]]*(#|$)/d; s/[[:space:]]+$//' "$key" | sort | sha256sum | cut -d' ' -f1)
      [[ $got == "${check#hash:}" ]] || fail "$key differs from the original PC" ;;
    link:*) [[ $(readlink "$key") == "${check#link:}" ]] || fail "$key links to $(readlink "$key")" ;;
    present)
      case $key in
        package:*) pacman -Qq "${key#package:}" &>/dev/null || fail "$key is not installed" ;;
        *) exists "$key" || fail "$key is missing" ;;
      esac ;;
    absent)
      case $key in
        package:*) ! pacman -Qq "${key#package:}" &>/dev/null || fail "$key is installed" ;;
        *) ! exists "$key" || fail "$key exists" ;;
      esac ;;
    optional) ;;
    packaged) { exists "$key" && ! grep -qxF -- "$key" "$inventory"; } || fail "$key isn't the packaged file" ;;
    run:*) output=$(bash -c "${check#run:}" 2>&1) || fail "$key: ${check#run:}: $output" ;;
    *) fail "$key: unknown check '$check'" ;;
  esac
done <"$dir/expected.tsv"

# The other direction: every local path of the new system has a row
cut -f1 "$dir/expected.tsv" | sort >"$dir/keys"
unexplained=$(comm -13 "$dir/keys" "$inventory")
[[ -z $unexplained ]] || fail "not in expected.tsv:"$'\n'"$unexplained"

# Explicitly installed packages, against the original PC's
left_out=$(sed -n 's/^package:\([^\t]*\)\t.*\tabsent\t.*/\1/p' "$dir/expected.tsv")
added=$(sed -n 's/^package:\([^\t]*\)\t.*\tpresent\t.*/\1/p' "$dir/expected.tsv")
wanted=$({ grep -vxF "$left_out" "$dir/host-explicit.txt"; echo "$added"; } | sort)
difference=$(diff <(echo "$wanted") <(pacman -Qqe | sort))
[[ -z $difference ]] || fail "explicit packages (< original PC, > here):"$'\n'"$difference"

echo "rows checked: $rows of $(grep -vc '^#' "$dir/expected.tsv"); paths in the inventory: $(wc -l <"$inventory");" \
  "explicit packages: $(pacman -Qqe | wc -l), $(wc -l <"$dir/host-explicit.txt") on the original PC"
echo "settings: $rows rows, $failures failures"
((failures == 0))
