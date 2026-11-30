"""QEMU/KVM helpers for testing eight-install.

Everything is written to disk images under the work directory
($EIGHT_VM_WORK, default ~/.cache/eight-vmtest), never to a real disk. The
installer is driven over the VM's serial console with keystrokes, the way a
person answers it; the installed system is unlocked on the VM's keyboard and
checked over SSH with a throwaway key.
"""
import glob
import os
import re
import shutil
import socket
import subprocess
import sys
import time

import pexpect

WORK = os.environ.get("EIGHT_VM_WORK", os.path.expanduser("~/.cache/eight-vmtest"))
OVMF = "/usr/share/edk2/x64"
ENTER, LEFT, DOWN = "\r", "\x1b[D", "\x1b[B"
PASS, USER_PASS, ROOT_PASS = "voidtest123", "userpass1", "rootpass1"


def iso():
    isos = sorted(glob.glob(f"{WORK}/archlinux-*-x86_64.iso"))
    if not isos:
        sys.exit(f"No Arch ISO in {WORK}; download and verify one first.")
    return isos[-1]


class VM:
    def __init__(self, name, secure_boot=False, disks=(("vda", 40),), port=2222):
        self.name, self.secure_boot, self.disks, self.port = name, secure_boot, disks, port
        self.dir = f"{WORK}/{name}"
        self.mon = f"{self.dir}/monitor"
        self.key = f"{self.dir}/testkey"
        self.proc = None

    # ---------------------------------------------------------------- setup
    def create(self):
        shutil.rmtree(self.dir, ignore_errors=True)
        os.makedirs(self.dir)
        for disk, size in self.disks:
            subprocess.run(["qemu-img", "create", "-q", "-f", "qcow2", f"{self.dir}/{disk}.qcow2", f"{size}G"], check=True)
        shutil.copy(f"{OVMF}/OVMF_VARS.4m.fd", f"{self.dir}/vars.fd")
        subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", self.key], check=True)
        subprocess.run(f"cd {self.dir} && bsdtar -xf {iso()} arch/boot/x86_64/vmlinuz-linux arch/boot/x86_64/initramfs-linux.img",
                       shell=True, check=True)
        return self

    def args(self):
        code = "OVMF_CODE.secboot.4m.fd" if self.secure_boot else "OVMF_CODE.4m.fd"
        machine = "q35,smm=on" if self.secure_boot else "q35"
        a = ["qemu-system-x86_64", "-enable-kvm", "-machine", machine, "-cpu", "host", "-m", "4096", "-smp", "4",
             "-drive", f"if=pflash,format=raw,readonly=on,file={OVMF}/{code}",
             "-drive", f"if=pflash,format=raw,file={self.dir}/vars.fd",
             "-netdev", f"user,id=n,hostfwd=tcp:127.0.0.1:{self.port}-:22", "-device", "virtio-net,netdev=n"]
        if self.secure_boot:
            a += ["-global", "driver=cfi.pflash01,property=secure,value=on"]
        for disk, _ in self.disks:
            a += ["-drive", f"file={self.dir}/{disk}.qcow2,if=virtio"]
        return a

    # ---------------------------------------------------------------- the ISO
    def boot_iso(self, log_name="iso.log"):
        """The live ISO on the serial console, logged in as root."""
        label = subprocess.run(["blkid", "-s", "LABEL", "-o", "value", iso()], capture_output=True, text=True).stdout.strip()
        self.log = open(f"{self.dir}/{log_name}", "w")
        self.con = pexpect.spawn(self.args()[0], self.args()[1:] + [
            "-cdrom", iso(), "-nographic",
            "-kernel", f"{self.dir}/arch/boot/x86_64/vmlinuz-linux",
            "-initrd", f"{self.dir}/arch/boot/x86_64/initramfs-linux.img",
            "-append", f"archisobasedir=arch archisolabel={label} console=ttyS0,115200"],
            encoding="utf-8", timeout=300, logfile=self.log, codec_errors="replace", dimensions=(50, 160))
        if self.con.expect([r"@archiso", r"login:"], timeout=240) == 1:
            self.con.sendline("root")
            self.con.expect("@archiso")
        self.shell("stty rows 50 cols 160")
        # SSH into the ISO with the test key, to look inside during a run.
        self.shell(f"install -d -m 700 /root/.ssh && echo '{open(self.key + '.pub').read().strip()}' > /root/.ssh/authorized_keys")
        return self

    def iso_ssh(self, command, timeout=60):
        r = subprocess.run(["ssh", "-p", str(self.port), "-i", self.key, "-o", "BatchMode=yes",
                            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                            "-o", "LogLevel=ERROR", "root@127.0.0.1", command],
                           capture_output=True, text=True, timeout=timeout)
        return r.stdout + r.stderr

    def shell(self, command, timeout=300):
        """Run a command on the ISO's root shell; return its output."""
        marker = f"__done_{time.monotonic_ns()}"
        self.con.sendline(f"{command}; echo {marker} $?")
        self.con.expect(rf"{marker} (\d+)", timeout=timeout)
        out = self.con.before
        status = int(self.con.match.group(1))
        self.con.expect("@archiso")
        return status, out

    def expect(self, pattern, timeout=120):
        """Wait for installer text; stop at once if the installer failed."""
        i = self.con.expect([pattern, r"This step failed", r"xx [^\r\n]+", r"Stopped; nothing"], timeout=timeout)
        if i:
            self.con.expect([pexpect.TIMEOUT], timeout=5)
            raise AssertionError(f"installer stopped: {self.con.after}\n{self.con.before[-3000:]}")
        return self.con.match

    def keys(self, *keys, pause=0.3):
        for k in keys:
            self.con.send(k)
            time.sleep(pause)

    def answer(self, text):
        self.keys(text, ENTER)

    def install(self, kernels="both", profile="balanced", ssh=True, dot=True, sb=False, enroll=False,
                disk="/dev/vda", interrupt_at=None, ssh_password=False):
        """Answer every question; return the recovery key."""
        self.shell("curl -fsSL http://10.0.2.2:8000/install.sh -o /root/install.sh")
        self.con.sendline("bash /root/install.sh")
        self.expect("Begin", timeout=300); self.keys(ENTER)
        self.expect("Keyboard"); self.expect("navigate"); self.keys(ENTER)
        self.expect("Everything on the disk you choose"); self.expect("navigate"); self.keys(ENTER)
        self.expect("Disk passphrase"); self.expect("characters or more"); self.answer(PASS)
        self.expect("again, to be sure"); self.answer(PASS)
        if self.con.expect([r"Use TRIM", r"Two kernels"], timeout=60) == 0:
            self.expect("toggle"); self.keys(ENTER); self.expect("Two kernels")
        self.expect("navigate")
        self.keys(*(() if kernels == "both" else (DOWN,)), ENTER)
        self.expect("network: lowercase"); self.expect("submit"); self.answer(f"vm{self.name}")
        self.expect("Your user, with sudo"); self.expect("submit"); self.answer("tester")
        self.expect("Used to log in"); self.expect("characters or more"); self.answer(USER_PASS)
        self.expect("again, to be sure"); self.answer(USER_PASS)
        self.expect("Only for emergency"); self.expect("characters or more"); self.answer(ROOT_PASS)
        self.expect("again, to be sure"); self.answer(ROOT_PASS)
        self.expect("system language"); self.expect("navigate"); self.keys(ENTER)
        self.expect("time zone"); self.expect("navigate"); self.keys(ENTER)
        self.expect("Allow SSH logins"); self.expect("toggle")
        if ssh:
            self.keys(LEFT, ENTER)
            self.expect("A key cannot be guessed"); self.expect("navigate")
            self.keys(*((DOWN, ENTER) if ssh_password else (ENTER,)))
            self.expect("Which public keys"); self.expect("navigate"); self.keys(DOWN, ENTER)  # Paste a key
            self.expect("sh-ed25519 AAAA"); self.answer(open(self.key + ".pub").read().strip())
            self.expect("Compare the fingerprints"); self.expect("toggle"); self.keys(ENTER)
            self.expect("Which networks"); self.expect("submit"); self.keys(ENTER)
        else:
            self.keys(ENTER)
        self.expect("Encrypt DNS"); self.expect("toggle"); self.keys(*((ENTER,) if dot else (LEFT, LEFT, ENTER)))
        self.expect("Balanced protects"); self.expect("navigate")
        self.keys(*((ENTER,) if profile == "balanced" else (DOWN, ENTER)))
        if self.secure_boot:
            self.expect("Sign the boot files"); self.expect("toggle")
            if sb:
                self.keys(LEFT, ENTER)
                if self.con.expect([r"Enroll the keys", r"Summary"], timeout=30) == 0:
                    self.expect("toggle"); self.keys(*((LEFT, ENTER) if enroll else (ENTER,)))
            else:
                self.keys(ENTER)
        self.expect("Type its name to install"); self.expect("submit"); self.answer(disk)
        m = self.expect(r"((?:[a-z]{8}-){7}[a-z]{8})", timeout=900)
        recovery = m.group(1)
        self.expect("first eight letters"); self.answer(recovery.split("-")[0])
        if interrupt_at:
            self.expect(interrupt_at, timeout=900)
            time.sleep(3)
            self.con.sendcontrol("c")
            self.con.expect("@archiso", timeout=120)
            return None
        self.expect("Installed and verified", timeout=2400)
        self.con.expect("@archiso", timeout=60)
        return recovery

    def poweroff(self):
        self.con.sendline("poweroff")
        self.con.expect(pexpect.EOF, timeout=120)
        self.log.close()

    # ---------------------------------------------------------------- the installed system
    def boot_disk(self):
        if os.path.exists(self.mon):
            os.remove(self.mon)
        self.proc = subprocess.Popen(self.args() + ["-display", "none", "-vga", "std",
                                                    "-serial", f"file:{self.dir}/boot-serial.log",
                                                    "-monitor", f"unix:{self.mon},server,nowait"],
                                     start_new_session=True)
        while not os.path.exists(self.mon):
            time.sleep(0.2)
        return self

    def hmp(self, command):
        s = socket.socket(socket.AF_UNIX)
        s.connect(self.mon)
        s.recv(4096)
        s.sendall((command + "\n").encode())
        time.sleep(0.12)
        s.close()

    def type(self, text):
        for ch in text:
            self.hmp("sendkey minus" if ch == "-" else f"sendkey {ch}")
        self.hmp("sendkey ret")

    def ssh_up(self):
        try:
            s = socket.create_connection(("127.0.0.1", self.port), 3)
            ok = s.recv(16).startswith(b"SSH")
            s.close()
            return ok
        except OSError:
            return False

    def unlock_and_wait(self, secret=PASS, first_wait=25, timeout=150):
        """Type the passphrase (or recovery key) at the LUKS prompt and wait
        for SSH; types it again if the first attempt came too early."""
        time.sleep(first_wait)
        self.type(secret)
        start = time.time()
        retyped = False
        while time.time() - start < timeout:
            if self.ssh_up():
                time.sleep(5)
                return True
            if not retyped and time.time() - start > 60:
                self.type(secret)
                retyped = True
            time.sleep(3)
        return False

    def password_login(self, password):
        """Whether an SSH login with this password (no key) gets a shell."""
        c = pexpect.spawn("ssh", ["-p", str(self.port), "-o", "PubkeyAuthentication=no", "-o", "StrictHostKeyChecking=no",
                                  "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR", "-o", "NumberOfPasswordPrompts=1",
                                  "tester@127.0.0.1", "echo PASSWORD-LOGIN-OK"], encoding="utf-8", timeout=60)
        if c.expect([r"[Pp]assword:", r"Permission denied", pexpect.EOF]) != 0:
            return False
        c.sendline(password)
        return c.expect([r"PASSWORD-LOGIN-OK", r"Permission denied", pexpect.EOF]) == 0

    def ssh(self, command, timeout=300):
        r = subprocess.run(["ssh", "-p", str(self.port), "-i", self.key, "-o", "BatchMode=yes",
                            "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null",
                            "-o", "LogLevel=ERROR", "-o", "ConnectTimeout=10", "tester@127.0.0.1", command],
                           capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout + r.stderr

    def sudo(self, command, timeout=600):
        return self.ssh(f"echo {USER_PASS} | sudo -S -p '' sh -c {sh_quote(command)}", timeout=timeout)

    def reboot_and_wait(self, secret=PASS):
        self.sudo("systemctl reboot")
        time.sleep(5)
        if self.proc.poll() is None:
            pass
        return self.unlock_and_wait(secret, first_wait=20)

    def shutdown(self):
        self.sudo("systemctl poweroff")
        try:
            self.proc.wait(timeout=120)
        except subprocess.TimeoutExpired:
            self.proc.kill()


def sh_quote(s):
    return "'" + s.replace("'", "'\\''") + "'"


class Results:
    def __init__(self, name):
        self.name, self.failed = name, []

    def check(self, label, ok, detail=""):
        print(f"  {'ok  ' if ok else 'FAIL'} {label}" + ("" if ok else f"\n       {detail.strip()[-800:]}"), flush=True)
        if not ok:
            self.failed.append(label)

    def done(self):
        print(f"{self.name}: {'passed' if not self.failed else 'FAILED: ' + ', '.join(self.failed)}", flush=True)
        return not self.failed


def contains(out, *words):
    return all(re.search(w, out, re.M) for w in words)
