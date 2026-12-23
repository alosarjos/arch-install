"""QEMU VMs for testing install.sh. Runs inside the localhost/arch-install-vm container."""
import argparse
import hashlib
import json
import re
import shutil
import socket
import struct
import subprocess
import sys
import time
import urllib.request
import uuid
from pathlib import Path

import pexpect
from pexpect.fdpexpect import fdspawn
from virt.firmware.efi import devpath
from virt.firmware.varstore import edk2

import serve

REPO = Path(__file__).resolve().parent.parent
BUILD = REPO / "build"
OVMF_CODE = "/usr/share/edk2/x64/OVMF_CODE.secboot.4m.fd"
OVMF_VARS = "/usr/share/edk2/x64/OVMF_VARS.4m.fd"

# Characters send_keys can type (US layout): char -> QEMU key codes pressed together.
KEYS = {c: [c] for c in "abcdefghijklmnopqrstuvwxyz0123456789"}
KEYS.update({" ": ["spc"], "\n": ["ret"], "-": ["minus"], ".": ["dot"],
             "/": ["slash"], ">": ["shift", "dot"]})


def fetch_iso():
    """Download the current Arch ISO to build/iso/ (once), verify it and return its path."""
    base = f"{serve.MIRROR}/iso/latest"
    with urllib.request.urlopen(f"{base}/sha256sums.txt", timeout=60) as resp:
        sums = resp.read().decode()
    digest, name = re.search(r"^(\w{64})\s+(archlinux-[\d.]+-x86_64\.iso)$", sums, re.M).groups()
    iso = BUILD / "iso" / name
    if not iso.exists():
        # Download under another name, so that the final name only ever holds a verified file.
        unverified = iso.with_name(f"{name}.{uuid.uuid4().hex}")
        try:
            serve.fetch(f"{base}/{name}", unverified)
            with unverified.open("rb") as f:
                if hashlib.file_digest(f, "sha256").hexdigest() != digest:
                    raise RuntimeError(f"sha256 mismatch for {name}")
            unverified.replace(iso)
        finally:
            unverified.unlink(missing_ok=True)
    return iso


class VM:
    def __init__(self, name, ram_mb=4096, cpus=4, disks=(), iso=None, tpm=False, sb="setup"):
        """A new VM: any earlier state in build/vm/<name>/ is deleted.

        disks: dicts {bus: "nvme"|"virtio"|"sata", size: "20G", path: optional}. A relative
        path is inside the VM directory; *.raw is a sparse raw image, anything else qcow2.
        """
        if sb not in ("setup", "user-disabled"):
            raise ValueError(f"unknown sb: {sb}")
        self.dir = BUILD / "vm" / name
        shutil.rmtree(self.dir, ignore_errors=True)
        self.dir.mkdir(parents=True)
        self.ram_mb, self.cpus, self.tpm = ram_mb, cpus, tpm
        self.iso = Path(iso) if iso else None
        self.console = None
        self._qemu = self._swtpm = self._qmp = self._sock = None

        self.disks = []
        for i, disk in enumerate(disks):
            if disk["bus"] not in ("nvme", "virtio", "sata"):
                raise ValueError(f"unknown bus: {disk['bus']}")
            path = self.dir / disk.get("path", f"disk{i}.qcow2")
            fmt = "raw" if path.suffix == ".raw" else "qcow2"
            if not path.exists():
                subprocess.run(["qemu-img", "create", "-q", "-f", fmt, path, disk["size"]],
                               check=True)
            self.disks.append((path, fmt, disk["bus"]))

        if sb == "setup":
            shutil.copy(OVMF_VARS, self.dir / "vars.fd")  # empty store: Setup Mode
        else:
            # Enroll throwaway PK/KEK/db. SecureBootEnable must be set to false explicitly,
            # or OVMF turns Secure Boot on as soon as it finds a PK.
            subprocess.run(["virt-fw-vars", "--input", OVMF_VARS, "--output",
                            self.dir / "vars.fd", "--enroll-generate", "arch-install-test",
                            "--no-microsoft", "--set-false", "SecureBootEnable"],
                           check=True, capture_output=True)

    def __enter__(self):
        return self

    def __exit__(self, *exc):
        self.stop()

    def _command(self, with_iso):
        d = self.dir
        cmd = [
            "qemu-system-x86_64", "-nodefaults", "-display", "none",
            # Secure Boot firmware needs SMM, and only SMM may write the flash.
            "-machine", "q35,accel=kvm,smm=on",
            "-global", "driver=cfi.pflash01,property=secure,value=on",
            "-global", "ICH9-LPC.disable_s3=1",  # S3 is unreliable with OVMF + SMM
            "-cpu", "host", "-smp", str(self.cpus), "-m", str(self.ram_mb),
            "-drive", f"if=pflash,format=raw,unit=0,readonly=on,file={OVMF_CODE}",
            "-drive", f"if=pflash,format=raw,unit=1,file={d}/vars.fd",
            "-device", "VGA",
            "-nic", "user,model=virtio-net-pci",
            "-device", "virtio-serial-pci",
            "-chardev", f"socket,id=hvc,path={d}/console.sock,server=on,wait=off",
            "-device", "virtconsole,chardev=hvc",
            "-qmp", f"unix:{d}/qmp.sock,server=on,wait=off",
        ]
        sata_port = 0  # q35 has a built-in AHCI controller with ports ide.0 .. ide.5
        for i, (path, fmt, bus) in enumerate(self.disks):
            cmd += ["-drive", f"if=none,id=disk{i},format={fmt},discard=unmap,file={path}"]
            if bus == "nvme":
                device = f"nvme,serial=nvme{i}"
            elif bus == "virtio":
                device = f"virtio-blk-pci,serial=virtio{i}"
            else:
                device = f"ide-hd,bus=ide.{sata_port},serial=sata{i}"
                sata_port += 1
            cmd += ["-device", f"{device},drive=disk{i}"]
        if with_iso and self.iso:
            # No bootindex anywhere: OVMF would then delete the NVRAM boot entries that the
            # installed system created. _boot_dvd_once() selects the DVD instead.
            cmd += ["-drive", f"if=none,id=cd,media=cdrom,readonly=on,file={self.iso}",
                    "-device", "ide-cd,bus=ide.5,drive=cd"]
        if self.tpm:
            cmd += ["-chardev", f"socket,id=tpmsock,path={d}/tpm.sock",
                    "-tpmdev", "emulator,id=tpm0,chardev=tpmsock",
                    "-device", "tpm-crb,tpmdev=tpm0"]
        return cmd

    def _boot_dvd_once(self):
        """Set BootNext to the DVD, like picking it once in a real machine's boot menu."""
        def node(kind, subkind, data):
            return struct.pack("<BBH", kind, subkind, 4 + len(data)) + data

        # PciRoot(0)/Pci(0x1F,0x2)/Sata(5,0xFFFF,0): port ide.5 of q35's AHCI controller
        path = (node(2, 1, struct.pack("<II", 0x0A0341D0, 0))
                + node(1, 1, struct.pack("<BB", 2, 0x1F))
                + node(3, 18, struct.pack("<HHH", 5, 0xFFFF, 0))
                + node(0x7F, 0xFF, b""))
        store = edk2.Edk2VarStore(str(self.dir / "vars.fd"))
        variables = store.get_varlist()
        # A high entry number, out of the way of the ones efibootmgr hands out.
        variables.set_boot_entry(0x00CD, "Test harness DVD", devpath.DevicePath(path))
        variables.set_boot_next(0x00CD)
        store.write_varstore(str(self.dir / "vars.fd"), variables)

    def start(self, with_iso=True):
        """Power on. with_iso=True boots the ISO (if the VM has one), else the NVRAM boot order."""
        if self._qemu and self._qemu.poll() is None:
            raise RuntimeError("VM is already running")
        self.stop()  # release what a VM that powered itself off left behind
        for name in ("console.sock", "qmp.sock", "tpm.sock"):
            (self.dir / name).unlink(missing_ok=True)
        if with_iso and self.iso:
            self._boot_dvd_once()
        with (self.dir / "qemu.log").open("a") as log:
            if self.tpm:
                (self.dir / "tpm").mkdir(exist_ok=True)
                self._swtpm = subprocess.Popen(
                    ["swtpm", "socket", "--tpm2", "--terminate",
                     "--tpmstate", f"dir={self.dir}/tpm",
                     "--ctrl", f"type=unixio,path={self.dir}/tpm.sock"],
                    stdout=log, stderr=log)
                self._wait_for(self.dir / "tpm.sock", self._swtpm)
            self._qemu = subprocess.Popen(self._command(with_iso), stdin=subprocess.DEVNULL,
                                          stdout=log, stderr=log)
        self._sock = self._connect("console.sock")
        self.console = fdspawn(self._sock.fileno(), encoding="utf-8",
                               codec_errors="replace", timeout=60)
        self.console.logfile_read = (self.dir / "console.log").open("a")
        self._qmp = self._connect("qmp.sock").makefile("rw")
        json.loads(self._qmp.readline())  # greeting
        self.qmp("qmp_capabilities")

    def _wait_for(self, path, process):
        deadline = time.monotonic() + 10
        while not path.exists():
            if process.poll() is not None or time.monotonic() > deadline:
                raise RuntimeError((self.dir / "qemu.log").read_text())
            time.sleep(0.05)

    def _connect(self, name):
        deadline = time.monotonic() + 10
        while True:
            sock = socket.socket(socket.AF_UNIX)
            try:
                sock.connect(str(self.dir / name))
                return sock
            except OSError:
                sock.close()
                if self._qemu.poll() is not None or time.monotonic() > deadline:
                    raise RuntimeError((self.dir / "qemu.log").read_text())
                time.sleep(0.05)

    def stop(self):
        """Hard power off (safe to call twice)."""
        for process in (self._qemu, self._swtpm):
            if process and process.poll() is None:
                process.kill()
                process.wait()
        if self.console:
            self.console.logfile_read.close()
            self._sock.close()
        if self._qmp:
            self._qmp.close()
        self._qemu = self._swtpm = self._qmp = self._sock = self.console = None

    def wait_exit(self, timeout=120):
        """Wait until the guest powers itself off."""
        deadline = time.monotonic() + timeout
        while self._qemu.poll() is None:
            if time.monotonic() > deadline:
                raise TimeoutError("VM did not power off")
            # Keep reading: a guest blocks if nobody drains its console.
            try:
                self.console.read_nonblocking(4096, timeout=0.2)
            except pexpect.TIMEOUT:
                pass
            except pexpect.EOF:
                time.sleep(0.2)
        self.stop()

    def login(self, user="root", password="", timeout=180):
        """Wait for the hvc0 getty, log in and switch to a plain bash, as run() expects."""
        deadline = time.monotonic() + timeout
        while True:
            self.console.send("\r")  # reprints the prompt if it came before we listened
            if self.console.expect(["login: ", pexpect.TIMEOUT], timeout=5) == 0:
                break
            if time.monotonic() > deadline:
                raise TimeoutError(f"no login prompt, see {self.dir}/console.log")
        self.console.send(f"{user}\r")
        if password:
            self.console.expect("(Password|Contraseña|Mot de passe) ?: ")  # in the guest's language
            self.console.send(f"{password}\r")
        # A shell prompt, possibly with colour codes before the trailing space.
        self.console.expect(r"[#$%](\x1b\[[0-9;]*m)* ")
        # No line editing: no tab completion or escape codes in what run() sends and reads.
        self.console.send("exec bash --norc --noprofile --noediting\r")
        self.console.expect(r"bash-[\d.]+[#$] ")

    def run(self, cmd, timeout=60):
        """Run a shell command on the logged-in console; returns (output, exit_code)."""
        mark = uuid.uuid4().hex
        # The echoed input holds "%s-B", never "<mark>-B", so only real output matches.
        # The braces make bash read the whole command before printing the first marker.
        self.console.send(f"printf '\\n%s-B\\n' {mark}; {{\n{cmd}\n}}; "
                          f"printf '\\n%s-E %d\\n' {mark} $?\n")
        self.console.expect(f"{mark}-B\r\n", timeout=timeout)
        self.console.expect(f"\r\n{mark}-E (\\d+)\r\n", timeout=timeout)
        output, code = re.sub(r"\x1b\[[\d;:]*[mK]|\r(?=\n)", "", self.console.before), int(self.console.match[1])
        self.console.expect(r"[#$] ")  # leave the next prompt consumed
        return output, code

    def qmp(self, cmd, args=None):
        self._qmp.write(json.dumps({"execute": cmd, "arguments": args or {}}) + "\n")
        self._qmp.flush()
        while True:
            line = self._qmp.readline()
            if not line:
                raise RuntimeError("QMP connection closed")
            reply = json.loads(line)
            if "error" in reply:
                raise RuntimeError(f"{cmd}: {reply['error']['desc']}")
            if "return" in reply:  # anything else is an event
                return reply["return"]

    def send_chord(self, *keys):
        """Press QEMU key codes together, e.g. send_chord("ctrl", "alt", "f2")."""
        self.qmp("send-key", {"keys": [{"type": "qcode", "data": k} for k in keys],
                              "hold-time": 20})
        time.sleep(0.05)  # let the key be released before the next one

    def send_keys(self, text):
        """Type on the VM's keyboard: a-z, 0-9, space, newline and - . / >"""
        for char in text:
            self.send_chord(*KEYS[char])

    def screenshot(self, path):
        self.qmp("screendump", {"filename": str(Path(path).resolve()), "format": "png"})


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    sub = parser.add_subparsers(dest="action", required=True)
    sub.add_parser("fetch-iso")
    run = sub.add_parser("run", help="boot the ISO, run one command on hvc0, power off")
    run.add_argument("--sb", default="setup", choices=("setup", "user-disabled"))
    run.add_argument("--tpm", action="store_true")
    run.add_argument("--disk", action="append", default=[], metavar="BUS:SIZE")
    run.add_argument("command")
    args = parser.parse_args()

    if args.action == "fetch-iso":
        print(fetch_iso())
        return 0
    disks = [dict(zip(("bus", "size"), d.split(":"))) for d in args.disk]
    with VM(f"cli-{uuid.uuid4().hex[:8]}", disks=disks, iso=fetch_iso(),
            tpm=args.tpm, sb=args.sb) as vm:
        vm.start()
        vm.login()
        output, code = vm.run(args.command, timeout=600)
    shutil.rmtree(vm.dir)  # kept only when something failed, for its logs
    print(output, end="")
    return code


if __name__ == "__main__":
    sys.exit(main())
