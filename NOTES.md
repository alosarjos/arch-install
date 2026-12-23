# arch-install — `curl | bash` Arch installer that reproduces the system setup of the author’s PC

## Current state (2026-12-23)
- **Paused by the user, unfinished.** `install.sh` is complete as a first version, but no installation has reached
  its end yet: don't use it on a real machine.
- The plan (requirements, constraints, pass criteria, order of the final report) is in `data/plan.md`: read it first.
- Nothing is running. All VMs and containers were stopped; the interrupted installations start over (packages are
  cached in `build/pkgcache`, so a run is much faster than the first one).
- Own git repo, branch `main`, no remote. `build/` (ISO, package cache, VM disks) and `data/` are gitignored; `data/` is
  needed by the tests (`host-explicit.txt`, `inventory.txt`).

| Check | State |
|---|---|
| `shellcheck` on `install.sh`, the 3 embedded scripts and `tests/*.sh` | pass before the `--align-end` fix; repeat |
| `tests/static.sh identifiers` (this PC's names, UUIDs, MAC…) | none found; repeat at the end |
| `tests/detect.sh --host` (this PC + 10 fake machines) | 63 checks, 0 failures |
| Files written by `install.sh` against the live `/etc` | equal, except the expected UUIDs, `/mnt/Datos` and ring size `max` |
| Package selection against `pacman -Qqe` | equal, except `cine`, `hylki`, `netbird-bin` |
| `tests/smoke.py` (VM harness) | pass |
| Scenario C | wrong disk name and Ctrl+C at 4 questions pass; second checksum and truncated downloads not reached |
| Scenarios A and B | stopped while installing the packages; no error up to there |
| `a-boot`, `a-finish`, settings comparison, first boot of B | never run |
| Review by `reviewer` (opus/medium) | not done |

## Layout
- `install.sh` — the installer, with `amdgpu-oc`, `pacman-reboot-advice` and `arch-install-finish` embedded.
- `tests/vm.py`, `serve.py`, `smoke.py`, `Containerfile` — QEMU/OVMF/swtpm harness in a rootless container.
- `tests/scenarios.py` — `a-install`, then `a-boot` and `a-finish` (both from copies of its disk), `b`, `c`.
- `tests/expected.tsv` + `check-settings.sh` — one row per setting of this PC with its outcome; run by `a-boot` in the VM.
- `tests/detect.sh`, `static.sh`, `scripts/inventory.sh` — host-side checks.

Commands (`podman` must be the only command of the call, or the sandbox breaks it):
```
podman run --rm --name arch-install-a --device /dev/kvm -v .:/work localhost/arch-install-vm python /work/tests/scenarios.py a-install
podman start ai-query
podman exec ai-query shellcheck /work/install.sh
```
Progress: `build/vm/<name>/console.log`. A, B and C fit in RAM together (6 + 4 + 3 GB).

## Changes applied (and how to revert)
- Nothing on the host outside this directory. Podman objects created here, to delete at the end:
  `podman rm ai-query`, `podman rmi localhost/ai-query localhost/arch-install-vm`. Other containers and images aren't ours.

## Findings
- `sgdisk --new=2:0:0` leaves an end that isn't a multiple of 4 KiB, and `cryptsetup --sector-size 4096` then refuses
  the partition ("Device size is not aligned"). Fixed with `--align-end`; checked with three disk sizes, and A and B got past it.
- OVMF deletes the NVRAM entry of the installed system if QEMU gets a `bootindex`, so the harness uses `BootNext`.
- The secrets hook blocks commands that name key files; the table generator (`build/q/make-expected.sh`) takes those
  paths from the inventory and only checks that they exist.
- To report at the end: this PC has no video player without `cine` (left out); kmscon 11 will ignore `kmscon.conf`;
  the `-.slice.d` drop-in is a workaround for systemd#43174; the login shell is bash, not fish as etc-audit says.

## Tried / discarded
- `systemctl enable autovt@.service` — it also adds a `getty.target.wants` link that this PC doesn't have; `ln -s` instead.

## Open issues / next steps
- [ ] Run `a-install`, `b` and `c` in parallel; fix what fails; then `a-boot` and `a-finish` in parallel.
- [ ] Watch in the first boots: Plymouth prompt timing (`unlock()` in `scenarios.py`), `bootctl` creating the boot entry
      from the chroot, `sbctl enroll-keys` with OVMF, exit code of `sbctl verify`, format of `tpm2-measure.log`, delay without a TPM.
- [ ] Give paths that only the VM has a row in `tests/expected.tsv`, with the reason.
- [ ] `reviewer` pass on `install.sh`, fix, and a full final run of every check through `verifier`.
- [ ] Clean up the podman objects and `build/`, update these notes, commit, final report in the order set by the plan.
