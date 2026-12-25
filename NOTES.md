# arch-install — `curl | bash` Arch installer that reproduces the system setup of the author’s PC

## Current state (2026-12-24)
- **Finished and tested in VMs; never run on real hardware.** `install.sh` is one self-contained file. Run it from the
  Arch ISO, booted in UEFI mode:
  `curl -fsSL https://raw.githubusercontent.com/alosarjos/arch-install/main/install.sh | bash`
- **Public repo** (remote `origin` on GitHub, branch `main`): no host names, local paths, addresses or IDs of the
  original PC in any file, these notes included. `build/` (ISO and package cache; the tests
  download them again, 4.4 GB) and `data/` are gitignored. `data/` is needed by the tests (`host-explicit.txt`, `inventory.txt`) and holds the original plan (`plan.md`).
- Last results. `showtime` (GNOME's video player, not on this PC) was added after the full run: A, B and the static checks
  were repeated with it; `a-finish` and `c` were not, as only the package list changed:

| Check | Result |
|---|---|
| `a-install` + `a-boot` (NVMe, TPM2, Setup Mode, all groups) | 0 failures: Secure Boot on, TPM2 + PIN, key pinned, LTS boots |
| Settings of VM A against `tests/expected.tsv`, both directions | 209 rows of 209, 0 failures |
| `a-finish` (another board that keeps old KEK/db, new TPM) | 0 failures |
| `b-install` + `b-boot` (virtio, no TPM, French, German keymap, second disk) | 0 failures |
| `c` (4 wrong names, Ctrl+C at 4 questions, 13 truncated downloads) | 0 failures, disk checksum unchanged |
| `tests/detect.sh --host` (this PC, 10 fake machines, answers) | 95 checks, 0 failures |
| `shellcheck`, `tests/static.sh identifiers` | clean, none found |

## Layout
- `install.sh` — the installer, with `amdgpu-oc`, `pacman-reboot-advice` and `arch-install-finish` embedded.
- `tests/vm.py`, `serve.py`, `smoke.py`, `Containerfile` — QEMU/OVMF/swtpm harness in a rootless container.
- `tests/scenarios.py` — the scenarios; `a-boot`/`a-finish` and `b-boot` start from what their `-install` leaves in `build/state`.
- `tests/expected.tsv` + `check-settings.sh` — one row per setting of this PC with its outcome; run by `a-boot` in the VM.
- `tests/detect.sh`, `static.sh`, `scripts/inventory.sh` — host-side checks.

Commands (`podman` must be the only command of the call, or the sandbox breaks it). A, B and C can run at once (13 GB of RAM):
```
podman build -t arch-install-vm tests
podman run --rm --name arch-install-a --device /dev/kvm -v .:/work localhost/arch-install-vm python /work/tests/scenarios.py a-install
podman run --rm -v .:/work localhost/arch-install-vm shellcheck /work/install.sh
bash tests/detect.sh --host ; bash tests/static.sh identifiers ; bash tests/static.sh extract DIR
```
Progress: `build/vm/<name>/console.log`.

## Changes applied (and how to revert)
- Nothing on the host outside this directory. The podman container and images made for the tests were deleted.

## Findings
- `sgdisk --new=2:0:0` can leave an end that isn't a multiple of 4 KiB, and `cryptsetup --sector-size 4096` refuses it: `--align-end`.
- `sbctl enroll-keys -f` fails if the firmware has no `dbDefault`/`KEKDefault`, and any enrolment fails while old KEK/db
  variables are immutable: `enroll_keys` passes `-f` only when they exist and runs `chattr -i` first.
- `sbctl sign -s` doesn't record a file that is already signed, and the mkinitcpio hook signs without `-s`: placeholders are
  signed before the UKIs exist, so that `rotate-keys` and `sign-all` know them. `sbctl verify` exits 0 with unsigned files.
- Plymouth reads keys through `XKBLAYOUT`, not the console keymap: only keymaps of `kbd-model-map` whose keys match are
  accepted, `us` goes first for non-Latin layouts, and ``^ ` ~ ' " # \ |`` are refused in the passphrase.
- `systemctl enable NetworkManager` also enables `NetworkManager-wait-online` (disabled here on purpose).
- The `volume-key` record exists in `/run/log/systemd/tpm2-measure.log` after a passphrase boot too, so one run of
  `arch-install-finish` enrolls the TPM2 and pins the key.
- OVMF deletes the NVRAM entry of the installed system if QEMU gets a `bootindex`, so the harness uses `BootNext`.
- About this PC, not changed: `cine` is its only video player (the installer has `showtime` instead); kmscon 11 will ignore
  `kmscon.conf`; the `-.slice.d` drop-in works around systemd#43174; `/etc/udev/hwdb.bin` and the empty `/etc/xml/catalog`
  are leftovers. `system/etc-audit` is wrong in two points: the login shell is bash, not fish, and
  `10-nerd-font-symbols.conf` was linked by hand, not by a pacman hook.

## Tried / discarded
- `systemctl enable autovt@.service` — it also adds a `getty.target.wants` link that this PC doesn't have; `ln -s` instead.
- `virt-fw-vars --enroll-generate … --delete PK` in one call — it deletes first, so the PK stays; two calls.

## Open issues / next steps
- [ ] First run on real hardware. Not covered by the VMs: vendor firmware (Setup Mode, option ROMs, boot entries), a real
      TPM, `amdgpu-oc` on a card, Wi-Fi, laptops, Intel and NVIDIA (only their detection is tested, with fake data), and
      typing at the boot prompt with keymaps other than `es` and `de-latin1` (compared key by key, not typed).
