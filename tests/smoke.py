"""Check of the harness itself. Exits non-zero on the first failure."""
import hashlib
import re
import time
import urllib.request

import serve
from vm import BUILD, REPO, VM, fetch_iso

GUID = "8be4df61-93ca-11d2-aa0d-00e098032b8c"  # EFI global variables


def check(what, got, want):
    if got != want:
        raise AssertionError(f"{what}: got {got!r}, want {want!r}")
    print(f"ok: {what}", flush=True)


def sh(vm, cmd, timeout=60):
    output, code = vm.run(cmd, timeout)
    if code:
        raise AssertionError(f"exit {code} from {cmd!r}: {output}")
    return output.strip()


def efivar(vm, name):
    # 4 bytes of attributes, then the one-byte value
    return sh(vm, f"od -An -tu1 /sys/firmware/efi/efivars/{name}-{GUID}").split()[-1]


def wait_for(vm, cmd, want):
    deadline = time.monotonic() + 30
    while (got := vm.run(cmd)[0].strip()) != want and time.monotonic() < deadline:
        time.sleep(1)
    return got


def main():
    iso = fetch_iso()
    work = BUILD / "smoke"
    work.mkdir(parents=True, exist_ok=True)

    script = REPO / "install.sh"
    if not script.is_file():
        script = work / "placeholder-install.sh"
        script.write_text("#!/bin/bash\necho placeholder installer\n")
    data = script.read_bytes()

    # A real small package, under whatever version the mirror has today.
    with urllib.request.urlopen(f"{serve.MIRROR}/core/os/x86_64/", timeout=60) as resp:
        package = re.search(r'href="(which-[^"/]+\.pkg\.tar\.zst)"', resp.read().decode())[1]
    cache = work / "pkgcache"  # own cache, so the first request is a real miss
    (cache / package).unlink(missing_ok=True)
    port = serve.start(script, cache)
    url = f"http://10.0.2.2:{port}"

    disks = [{"bus": "nvme", "size": "8G"}, {"bus": "sata", "size": "9G", "path": "sata.raw"},
             {"bus": "virtio", "size": "10G"}]
    with VM("smoke-setup", ram_mb=3072, disks=disks, iso=iso, tpm=True, sb="setup") as a, \
         VM("smoke-user", ram_mb=3072, iso=iso, tpm=False, sb="user-disabled") as b:
        a.start()
        b.start()  # both at once
        a.login()
        print("uname -r:", sh(a, "uname -r"))
        sh(a, "test -d /sys/firmware/efi")
        check("setup: SetupMode", efivar(a, "SetupMode"), "1")
        check("setup: TPM version", sh(a, "cat /sys/class/tpm/tpm0/tpm_version_major"), "2")
        lsblk = sh(a, "lsblk -dnbro TRAN,TYPE,SIZE")
        found = sorted((f[0], int(f[2]) >> 30) for f in map(str.split, lsblk.splitlines())
                       if len(f) == 3 and f[1] == "disk")
        check("disks by bus and size", found, [("nvme", 8), ("sata", 9), ("virtio", 10)])
        check("exit code is reported", a.run("false")[1], 1)

        digest = hashlib.sha256(data).hexdigest()
        check("install.sh is identical",
              sh(a, f"curl -sSf {url}/install.sh | sha256sum").split()[0], digest)
        check("install.sh?cut=10", sh(a, f"curl -sSf '{url}/install.sh?cut=10' | wc -c"), "10")
        for state in ("miss", "hit"):
            got = sh(a, f"curl -sSf -D /tmp/h -o /tmp/p {url}/pkg/{package} && "
                        "grep -i '^x-cache:' /tmp/h && sha256sum /tmp/p", timeout=120).split()
            want = hashlib.sha256((cache / package).read_bytes()).hexdigest()
            check(f"/pkg/ {state}", got[1:3], [state, want])
        check("/pkg/ unknown file", sh(a, "curl -s -o /dev/null -w '%{http_code}' "
                                          f"{url}/pkg/no-such-package.pkg.tar.zst", 120), "404")

        # Keyboard and screen. The ISO logs root in on tty1 by itself.
        shot = work / "tty1.png"
        shot.unlink(missing_ok=True)
        a.send_keys("echo x > /tmp/k\n")
        check("typed on tty1", wait_for(a, "cat /tmp/k", "x"), "x")
        a.screenshot(shot)
        check("screenshot is a PNG", shot.read_bytes()[:8], b"\x89PNG\r\n\x1a\n")
        a.send_chord("ctrl", "alt", "f2")
        check("ctrl-alt-f2", wait_for(a, "cat /sys/class/tty/tty0/active", "tty2"), "tty2")

        b.login()
        check("user-disabled: SetupMode", efivar(b, "SetupMode"), "0")
        check("user-disabled: SecureBoot", efivar(b, "SecureBoot"), "0")
        check("user-disabled: no TPM", b.run("test -e /sys/class/tpm/tpm0")[1], 1)

        # What an installer leaves behind: a partition and a firmware boot entry.
        sh(a, "printf 'label: gpt\\nsize=64M,type=U\\n' | sfdisk -q /dev/nvme0n1 && udevadm settle && "
              "efibootmgr -q -c -d /dev/nvme0n1 -p 1 -L smoke-entry -l '\\EFI\\smoke.efi'")
        a.console.send("poweroff\r")
        a.wait_exit()
        print("ok: poweroff", flush=True)

        # Same VM again, without the ISO: blank disks, so no Linux login may appear.
        a.start(with_iso=False)
        try:
            a.login(timeout=20)
        except TimeoutError:
            print("ok: start without ISO does not boot the ISO", flush=True)
        else:
            raise AssertionError("booted something without an ISO or an installed system")
        a.stop()

        # And the ISO once more: disk and NVRAM must have survived both boots.
        a.start()
        a.login()
        sh(a, "test -b /dev/nvme0n1p1")
        print("ok: partition persisted")
        sh(a, "efibootmgr | grep smoke-entry")
        print("ok: NVRAM boot entry persisted")

    print("PASS")


if __name__ == "__main__":
    main()
