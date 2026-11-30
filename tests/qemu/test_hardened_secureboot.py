#!/usr/bin/env python3
"""One kernel, hardened profile, Secure Boot: keys enrolled during the
install from setup mode, then the system boots with Secure Boot enforced,
lockdown on, and stays signed and bootable after a kernel update. SSH with a
key or the password."""
import sys

from eightvm import USER_PASS, VM, Results, contains

r = Results("hardened, Secure Boot")
vm = VM("secureboot", secure_boot=True, port=2223).create().boot_iso()
status, out = vm.shell("od -An -t u1 /sys/firmware/efi/efivars/SetupMode-8be4df61-93ca-11d2-aa0d-00e098032b8c")
r.check("firmware starts in setup mode", out.split()[-1] == "1", out)
vm.install(kernels="linux", profile="hardened", ssh=True, dot=True, sb=True, enroll=True, ssh_password=True)
vm.poweroff()

vm.boot_disk()
r.check("boots with the passphrase", vm.unlock_and_wait())

def ok(label, command, *patterns, root=False):
    status, out = (vm.sudo if root else vm.ssh)(command)
    r.check(label, status == 0 and contains(out, *patterns), out)

ok("Secure Boot enforced with eight's keys", "bootctl status --no-pager", r"Secure Boot: enabled \(user\)", root=True)
CHAIN = (r"systemd-bootx64\.efi is signed", r"BOOTX64\.EFI is signed", r"eight/linux\.efi is signed",
         r"eight/linux-fallback\.efi is signed")
ok("boot chain signed", "sbctl verify", *CHAIN, root=True)
ok("kernel lockdown (integrity)", "cat /sys/kernel/security/lockdown", r"\[integrity\]")
ok("hardened command line", "cat /proc/cmdline", "init_on_free=1", "slab_nomerge", "vsyscall=none", "lockdown=integrity")
ok("hardened sysctl", "sysctl -n kernel.io_uring_disabled net.ipv4.tcp_timestamps net.ipv4.conf.all.rp_filter",
   r"^2$", r"^0$", r"^1$", root=True)
ok("/dev/shm noexec", "findmnt -no OPTIONS /dev/shm", "noexec")
ok("one kernel's entries only", "bootctl list --no-pager", "eight-linux.conf", "eight-linux-fallback.conf", root=True)
ok("no failed units", "systemctl --failed --no-legend | wc -l", r"^0$")
r.check("SSH logs in with the password", vm.password_login(USER_PASS))
r.check("a wrong password is refused", not vm.password_login("not-the-password"))
ok("root cannot log in, passwords as chosen", "sshd -T | grep -iE '^(permitrootlogin|passwordauthentication) '",
   r"(?i)permitrootlogin no", r"(?i)passwordauthentication yes", root=True)
ok("eight-ssh reports key or password", "eight-ssh", "a key or the password")
vm.sudo("faillock --user tester --reset")

# A kernel update: reinstalling linux rebuilds both images; sbctl signs them,
# eight's hook updates entries and the ESP copy, snap-pac takes snapshots.
ok("kernel update", "pacman -S --noconfirm linux", root=True)
ok("boot chain still signed after the update", "sbctl verify", *CHAIN, root=True)
ok("snapshots around the update", "snapper list", r"pacman -S --noconfirm linux", root=True)
r.check("boots after the kernel update with Secure Boot", vm.reboot_and_wait())
ok("Secure Boot still enforced", "bootctl status --no-pager", r"Secure Boot: enabled \(user\)", root=True)
vm.shutdown()
sys.exit(not r.done())
