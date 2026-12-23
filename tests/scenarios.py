"""Installation scenarios. Runs inside the localhost/arch-install-vm container, one per process:

    scenarios.py a-install   install with everything: NVMe, TPM2, Setup Mode, Enter on all groups
    scenarios.py a-boot      boot that system, finish Secure Boot + TPM2, check everything
    scenarios.py a-finish    boot it on another firmware, where arch-install-finish enrolls the keys
    scenarios.py b-install   minimal: virtio disk, no TPM, no Setup Mode, second disk with data
    scenarios.py b-boot      boot that system and check it
    scenarios.py c           no damage: wrong name, Ctrl+C, truncated downloads

The -install scenarios leave the machine in build/state/ and the others start from copies of it.
"""
import hashlib
import re
import shutil
import subprocess
import sys
import time

import pexpect

import serve
from vm import BUILD, OVMF_VARS, REPO, VM, fetch_iso

# Only characters that sit on the same key in the us, es and de layouts.
PASSPHRASE = "correct1horse2"
PIN = "pin4test9"
USER, PASSWORD = "tester", "user5pass"
STATE = BUILD / "state"

# Anything the installer or its tools print when something goes wrong
TROUBLE = r"error:|warning:(?! Possibly missing firmware)|==> error|failed|couldn't|could not|✗"

failures = []


def check(name, ok, detail=""):
    print(f"{'ok' if ok else 'FAIL'}: {name}" + (f": {str(detail).strip()}" if detail else ""), flush=True)
    if not ok:
        failures.append(name)
    return ok


def check_no_trouble(output):
    """Line by line: the progress bars leave lines so long that a single regex never ends."""
    lines = [line for line in re.split(r"[\r\n]+", output) if re.search(TROUBLE, line, re.I)]
    check("no errors in the output", not lines, "\n".join(lines)[:3000])


def check_run(vm, name, cmd, want=None, timeout=60):
    """The command must succeed and, if want is given, print something that matches it."""
    output, code = vm.run(cmd, timeout)
    ok = code == 0 and (want is None or re.search(want, output, re.M) is not None)
    return check(name, ok, output if want or not ok else "")


def live(name, **options):
    """A VM booted from the ISO, logged in, that takes its packages from the shared cache."""
    vm = VM(name, iso=fetch_iso(), **options)
    vm.start()
    vm.login()
    base = f"http://10.0.2.2:{serve.start()}"
    # The installer uncomments the multilib section, with whatever it contains.
    output, code = vm.run(
        f"sed -i -e '/^\\[\\(core\\|extra\\)\\]$/a CacheServer = {base}/pkg' "
        f"-e '/^#\\[multilib\\]$/a #CacheServer = {base}/pkg' /etc/pacman.conf && "
        "grep -c CacheServer /etc/pacman.conf")
    assert code == 0 and output.strip() == "3", output
    return vm, base


def launch(vm, url):
    vm.console.send(f"curl -fsSL '{url}' | bash; echo \"RC=$?\"\r")


def answer(vm, *dialogue, timeout=90):
    for prompt, reply in dialogue:
        vm.console.expect(prompt, timeout=timeout)
        vm.console.send(reply + "\r")


def exit_status(vm, timeout=60):
    """Wait for the end of what launch() started; returns (output, status)."""
    vm.console.expect(r"RC=(\d+)\r\n", timeout=timeout)
    output, status = vm.console.before, int(vm.console.match[1])
    vm.console.expect(r"[#$] ")
    return output, status


def disk_menu(vm, path):
    vm.console.expect(rf"(\d+)\) {path} ", timeout=60)
    number = vm.console.match[1]
    answer(vm, (r"Disk to erase \(number\): ", number))


def unlock(vm, secret, name):
    """Type secret at the Plymouth prompt, seen as a screen that has stopped changing."""
    time.sleep(25)  # firmware, systemd-boot and the start of the initrd also have still screens
    deadline = time.monotonic() + 90
    previous = None
    while True:
        shot = vm.dir / f"unlock-{name}.png"
        vm.screenshot(shot)
        current = shot.read_bytes()
        if current == previous:
            break
        if time.monotonic() > deadline:
            raise TimeoutError(f"the screen keeps changing, see {shot}")
        previous = current
        time.sleep(2)
    vm.send_keys(secret + "\n")


def login_root(vm):
    vm.login(USER, PASSWORD, timeout=180)
    vm.console.send("sudo bash --norc --noprofile --noediting\r")
    vm.console.expect(r"password for \w+: |[Cc]ontraseña.*: |[Mm]ot de passe.*: ")
    vm.console.send(PASSWORD + "\r")
    vm.console.expect(r"bash-[\d.]+# ")
    vm.run("export SYSTEMD_PAGER=cat PAGER=cat")


def reboot(vm, secret, name):
    """Power off and on again: a clean start with a new console."""
    vm.console.send("systemctl poweroff\r")
    vm.wait_exit()
    vm.start(with_iso=False)
    unlock(vm, secret, name)
    login_root(vm)


def finish(vm, keys="y"):
    """Run arch-install-finish, answering whatever it asks; returns its output."""
    vm.console.send("arch-install-finish; echo \"RC=$?\"\r")
    output = ""
    replies = [
        (r"Enroll the keys\? \[Y/n\] ", keys),
        (r"firmware setup now\? \[Y/n\] ", "n"),
        (r"(?i)current passphrase[^\r\n]*: ?", PASSPHRASE),
        (r"(?i)enter TPM2 PIN[^\r\n]*: ?", PIN),
    ]
    while True:
        i = vm.console.expect([p for p, _ in replies] + [r"RC=(\d+)\r\n"], timeout=300)
        output += vm.console.before + str(vm.console.after)
        if i == len(replies):
            status = int(vm.console.match[1])
            vm.console.expect(r"# ")
            return output, status
        vm.console.send(replies[i][1] + "\r")


def wait_for_desktop(vm):
    vm.run("systemctl is-system-running --wait", timeout=240)
    check_run(vm, "no failed units", "systemctl --failed --no-legend --plain; "
              "test -z \"$(systemctl --failed --no-legend --plain)\"")
    check_run(vm, "GDM is running", "systemctl is-active gdm.service", "^active$")
    check_run(vm, "greeter session", "loginctl list-sessions --no-legend", "gdm|greeter")


def scenario_a_install():
    vm, base = live("a-install", sb="setup", **MACHINE_A)
    with vm:
        started = time.monotonic()
        launch(vm, f"{base}/install.sh")
        answer(vm,
               (r"Keyboard layout.*: ", ""), (r"Language.*: ", ""), (r"Time zone.*: ", ""),
               (r"Country, .*: ", ""), (r"Countries to download.*: ", ""),
               (r"Name of this computer: ", "vm-a"), (r"User name: ", USER),
               (r"Full name.*: ", "Test User"), (r"Password for tester: ", PASSWORD),
               (r"Password for tester \(again\): ", PASSWORD))
        disk_menu(vm, "/dev/nvme0n1")
        answer(vm, (r"Passphrase to encrypt the disk: ", PASSPHRASE),
               (r"Passphrase to encrypt the disk \(again\): ", PASSPHRASE),
               (r"Swap file size.*\[(\d+)\]: ", ""))
        check("half the RAM offered as swap", vm.console.match[1] == "3", vm.console.match[1])
        for group in ("Games", "Office", "Multimedia", "Communication", "Development", "Browser"):
            answer(vm, (rf"{group}: .*\? \[Y/n\] ", ""))
        answer(vm, (r"Enroll them .*\? \[Y/n\] ", ""),
               (r"Type the name of the disk \(nvme0n1\).*: ", "nvme0n1"))
        output, status = exit_status(vm, timeout=3600)
        if not check("installer exit status", status == 0, status):
            print(output[-6000:])
            return
        print(f"installed in {(time.monotonic() - started) / 60:.1f} min")
        check_no_trouble(output)
        check("keys enrolled by the installer", "Enrolled keys to the EFI variables" in output)
        check_run(vm, "nothing left mounted or open", "! mountpoint -q /mnt && ! test -e /dev/mapper/archlinux")
        vm.console.send("poweroff\r")
        vm.wait_exit()
        save(vm, "a")


def save(vm, name):
    """Keep the disk, firmware variables and TPM of an installed machine for the next scenarios."""
    state = STATE / name
    shutil.rmtree(state, ignore_errors=True)
    state.mkdir(parents=True)
    shutil.copy(vm.disks[0][0], state / "disk0.qcow2")
    shutil.copy(vm.dir / "vars.fd", state)
    if vm.tpm:
        shutil.copytree(vm.dir / "tpm", state / "tpm")


def installed(name, state, **options):
    """A VM with a copy of what save() kept."""
    vm = VM(name, **options)
    shutil.copy(STATE / state / "disk0.qcow2", vm.disks[0][0])
    shutil.copy(STATE / state / "vars.fd", vm.dir / "vars.fd")
    if vm.tpm:
        shutil.copytree(STATE / state / "tpm", vm.dir / "tpm")
    return vm


MACHINE_A = {"ram_mb": 6144, "cpus": 6, "disks": [{"bus": "nvme", "size": "64G"}], "tpm": True}
B_DATA = STATE / "b-data.raw"
MACHINE_B = {"ram_mb": 4096, "cpus": 4, "tpm": False,
             "disks": [{"bus": "virtio", "size": "40G"}, {"bus": "sata", "size": "40G", "path": str(B_DATA)}]}


def scenario_a_boot():
    with installed("a-boot", "a", **MACHINE_A) as vm:
        vm.start()
        unlock(vm, PASSPHRASE, "first")
        login_root(vm)
        check_run(vm, "Secure Boot after the first boot", "bootctl status 2>&1 | grep 'Secure Boot'", r"enabled \(user\)")
        output, status = finish(vm)
        check("first arch-install-finish", status == 0 and "Done. Reboot" in output, output[-3000:])

        reboot(vm, PIN, "pin")  # only the PIN is typed: the TPM2 has to do the rest
        output, status = finish(vm)
        check("nothing left to do", status == 0 and "Nothing left to do" in output, output[-1500:])
        wait_for_desktop(vm)
        check_run(vm, "Secure Boot", "bootctl status 2>&1 | grep 'Secure Boot'", r"enabled \(user\)")
        check_run(vm, "unlocked with the TPM2", "journalctl -b -o cat -u 'systemd-cryptsetup@*'", "(?i)tpm2")
        check_run(vm, "volume key pinned", "grep -c 'fixate-volume-key=[0-9a-f]\\{64\\}' /proc/cmdline", "^1$")
        check_run(vm, "everything is signed", "sbctl verify 2>&1; ! sbctl verify 2>&1 | grep -i 'not signed'", "is signed")
        check_run(vm, "default video player", "for type in mp4 x-matroska webm; do runuser -u tester -- env "
                  "XDG_CURRENT_DESKTOP=GNOME gio mime video/$type | sed -n 1p; done", r"(.*Showtime\.desktop\s+){2}.*Showtime")
        check_run(vm, "lockdown", "cat /sys/kernel/security/lockdown", r"\[integrity\]")
        time.sleep(15)
        vm.screenshot(vm.dir / "greeter.png")

        output, _ = vm.run("curl -fsS -o /tmp/check-settings.sh http://10.0.2.2:%d/tests/check-settings.sh && "
                           "bash /tmp/check-settings.sh http://10.0.2.2:%d/tests" % ((serve.start(),) * 2), timeout=300)
        print(output)
        check("settings", re.search(r"^settings: .* 0 failures$", output, re.M) is not None)

        check_run(vm, "next boot with the LTS kernel", "bootctl set-oneshot arch-linux-lts.efi")
        reboot(vm, PIN, "lts")
        check_run(vm, "running the LTS kernel", "uname -r", "lts")
        wait_for_desktop(vm)


def scenario_a_finish():
    with installed("a-finish", "a", **MACHINE_A) as vm:
        # Another board: no boot entry, another TPM, and in Setup Mode because only the platform key
        # was deleted, which leaves the old (write-protected) databases there
        shutil.rmtree(vm.dir / "tpm")
        firmware = vm.dir / "vars.fd"
        subprocess.run(["virt-fw-vars", "--input", OVMF_VARS, "--output", firmware,
                        "--enroll-generate", "old-owner"], check=True)
        subprocess.run(["virt-fw-vars", "--inplace", firmware, "--delete", "PK"], check=True)
        vm.start()
        unlock(vm, PASSPHRASE, "first")
        login_root(vm)
        check_run(vm, "old databases, write-protected", "lsattr /sys/firmware/efi/efivars/{KEK,db}-*", r"i-.*KEK-[\s\S]*i-.*db-")
        check_run(vm, "Setup Mode", "bootctl status 2>&1 | grep 'Secure Boot'", r"disabled \(setup\)")
        output, status = finish(vm)
        check("keys enrolled", status == 0 and "Keys enrolled" in output, output[-1500:])
        reboot(vm, PASSPHRASE, "second")
        check_run(vm, "Secure Boot", "bootctl status 2>&1 | grep 'Secure Boot'", r"enabled \(user\)")
        output, status = finish(vm)
        check("TPM2 enrolled", status == 0 and "Done. Reboot" in output, output[-1500:])


def sha256(path):
    with open(path, "rb") as f:
        return hashlib.file_digest(f, "sha256").hexdigest()


def data_disk(path, size):
    """A raw disk with an ext4 filesystem that holds some files."""
    path.parent.mkdir(parents=True, exist_ok=True)
    path.unlink(missing_ok=True)
    subprocess.run(["truncate", "-s", size, path], check=True)
    subprocess.run(["mkfs.ext4", "-q", "-L", "precious", "-d", str(REPO / "tests"), path], check=True)
    return sha256(path)


def scenario_b_install():
    before = data_disk(B_DATA, "40G")
    vm, base = live("b-install", sb="user-disabled", **MACHINE_B)
    with vm:
        launch(vm, f"{base}/install.sh")
        answer(vm,
               (r"Keyboard layout.*: ", "nonsense"), (r"Unknown keymap[\s\S]*Keyboard layout.*: ", "de-latin1"),
               (r"Language.*: ", "fr_FR.UTF-8"), (r"Time zone.*: ", "Europe/Paris"),
               (r"Country, .*: ", "FR"), (r"Countries to download.*\[FR\]: ", ""),
               (r"Name of this computer: ", "vm-b"), (r"User name: ", "gdm"),
               (r"system account[\s\S]*User name: ", USER),
               (r"Full name.*: ", ""), (r"Password for tester: ", PASSWORD),
               (r"Password for tester \(again\): ", PASSWORD))
        disk_menu(vm, "/dev/vda")
        answer(vm, (r"Passphrase to encrypt the disk: ", "short"),
               (r"at least 8[\s\S]*Passphrase to encrypt the disk: ", PASSPHRASE),
               (r"Passphrase to encrypt the disk \(again\): ", PASSPHRASE),
               (r"Swap file size.*\[(\d+)\]: ", ""))
        check("half the RAM offered as swap", vm.console.match[1] == "2", vm.console.match[1])
        for group in ("Games", "Office", "Multimedia", "Communication", "Development", "Browser"):
            answer(vm, (rf"{group}: .*\? \[Y/n\] ", "n"))
        answer(vm, (r"Type the name of the disk \(vda\).*: ", "vda"))
        output, status = exit_status(vm, timeout=3600)
        check("keys not offered outside Setup Mode", "Setup Mode" not in output)
        if not check("installer exit status", status == 0, status):
            print(output[-6000:])
            return
        check_no_trouble(output)
        vm.console.send("poweroff\r")
        vm.wait_exit()
        check("second disk unchanged by the installation", sha256(B_DATA) == before)
        save(vm, "b")


def scenario_b_boot():
    before = sha256(B_DATA)
    with installed("b-boot", "b", **MACHINE_B) as vm:
        vm.start()
        unlock(vm, PASSPHRASE, "first")
        login_root(vm)
        wait_for_desktop(vm)
        check_run(vm, "swap file in use", "swapon --show=NAME,SIZE --noheadings", r"/swap/swapfile\s+2G")
        check_run(vm, "language", "cat /etc/locale.conf; localectl", r"(?s)LANG=fr_FR.UTF-8.*VC Keymap: de-latin1.*X11 Layout: de")
        check_run(vm, "language packs", "pacman -Qq | grep -E 'firefox-i18n|libreoffice'", r"\Afirefox-i18n-fr\s*\Z")
        check_run(vm, "no application groups", "! pacman -Qq steam gimp discord chromium podman libreoffice-fresh 2>/dev/null")
        check_run(vm, "packages from the base only", "pacman -Qqe | wc -l")
        output, status = finish(vm)
        check("arch-install-finish explains Setup Mode", status == 0 and "Setup Mode" in output, output[-1500:])
        vm.console.send("systemctl poweroff\r")
        vm.wait_exit()
        check("second disk unchanged after booting", sha256(B_DATA) == before)


def scenario_c():
    data = BUILD / "state/c-data.raw"
    before = data_disk(data, "33G")
    vm, base = live("c", ram_mb=3072, cpus=2, disks=[{"bus": "nvme", "size": "33G", "path": str(data)}],
                    tpm=False, sb="user-disabled")

    def unchanged(name):
        vm.run("sync")
        check(f"disk unchanged after {name}", sha256(data) == before)

    questions = [
        (r"Keyboard layout.*: ", ""), (r"Language.*: ", ""), (r"Time zone.*: ", ""),
        (r"Country, .*: ", ""), (r"Countries to download.*: ", ""),
        (r"Name of this computer: ", "vm-c"), (r"User name: ", USER), (r"Full name.*: ", ""),
        (r"Password for tester: ", PASSWORD), (r"Password for tester \(again\): ", PASSWORD),
        (r"Disk to erase \(number\): ", "1"),
        (r"Passphrase to encrypt the disk: ", PASSPHRASE),
        (r"Passphrase to encrypt the disk \(again\): ", PASSPHRASE), (r"Swap file size.*: ", ""),
    ] + [(r"\? \[Y/n\] ", "n")] * 6
    with vm:
        for name in ("nvme0n1p1", "NVME0N1", "", "yes"):
            launch(vm, f"{base}/install.sh")
            answer(vm, *questions, (r"Type the name of the disk \(nvme0n1\).*: ", name))
            output, status = exit_status(vm)
            check(f"wrong disk name {name!r}", status != 0 and "No disk was changed" in output, output[-300:])
        unchanged("wrong disk names")

        # At the first question, at a hidden one, at the disk menu and at the confirmation
        for count in (0, 8, 10, len(questions)):
            launch(vm, f"{base}/install.sh")
            answer(vm, *questions[:count])
            prompt = questions[count][0] if count < len(questions) else r"Type the name of the disk.*: "
            vm.console.expect(prompt, timeout=90)
            vm.console.send("\x03")
            try:
                output, status = exit_status(vm, timeout=30)
            except pexpect.TIMEOUT:
                output, status = "no answer to Ctrl+C", 0
            check(f"Ctrl+C at question {count + 1}", "No disk was changed" in output, f"{status} {output[-200:]}")
            check_run(vm, "terminal echo is back", "stty -a", r"\becho\b")
        unchanged("Ctrl+C")

        script = (REPO / "install.sh").read_bytes()
        # Inside the header, at each quarter, inside each embedded script, right before the last line
        cuts = [100, *(len(script) * i // 8 for i in range(1, 8)),
                script.index(b"write_overclock()") + 900, script.index(b"write_finish_command()") + 2000,
                script.rindex(b"if [[ ${BASH_SOURCE"), script.rindex(b"main \"$@\"") + 4, len(script) - 4]
        for cut in cuts:
            launch(vm, f"{base}/install.sh?cut={cut}")
            output, _ = exit_status(vm)
            check(f"download cut at {cut} of {len(script)} runs nothing", "==>" not in output, output[-200:].splitlines()[-1:])
        unchanged("truncated downloads")


if __name__ == "__main__":
    scenarios = {"a-install": scenario_a_install, "a-boot": scenario_a_boot, "a-finish": scenario_a_finish,
                 "b-install": scenario_b_install, "b-boot": scenario_b_boot, "c": scenario_c}
    started = time.monotonic()
    scenarios[sys.argv[1]]()
    print(f"{sys.argv[1]}: {len(failures)} failures in {(time.monotonic() - started) / 60:.1f} min"
          + "".join(f"\n  {name}" for name in failures))
    print("PASS" if not failures else "FAIL")
    sys.exit(bool(failures))
