#!/usr/bin/env python3
"""Ctrl+C in the middle of the install leaves nothing mounted or open, and a
second run installs cleanly. Then a package change is rolled back from the
Arch ISO (eight-rollback --offline) and the system boots without it."""
import re
import sys

from eightvm import PASS, VM, Results, contains

r = Results("interruption, offline rollback")
vm = VM("interrupt", port=2224).create().boot_iso()

# Interrupt while the base system downloads.
vm.install(kernels="linux", ssh=True, dot=False, interrupt_at="Retrieving packages")
status, out = vm.shell("mountpoint /run/eight-install/root; ls /dev/mapper; findmnt -rno TARGET | grep -c eight-install || true")
r.check("nothing left mounted", "is not a mountpoint" in out, out)
r.check("no mapping left open", "eight-install-root" not in out, out)
screens = open(f"{vm.dir}/iso.log", errors="replace").read()
r.check("told what happened to the disk", contains(screens, r"was partly written and needs a new install"))

# A second run on the same, partly written disk.
recovery = vm.install(kernels="linux", ssh=True, dot=False)
r.check("second run completes", bool(recovery))
vm.poweroff()

# A change to roll back: a package installed on the running system.
vm.boot_disk()
r.check("boots", vm.unlock_and_wait())
status, out = vm.sudo("pacman -S --noconfirm tree && tree --version")
r.check("package installed", status == 0 and "tree" in out, out)
vm.shutdown()

# From the ISO: unlock, list, roll back to the snapshot before tree.
vm.boot_iso("iso-rescue.log")
status, out = vm.shell(f"printf '%s' '{PASS}' | cryptsetup open --key-file - /dev/vda2 cryptroot && "
                       "mount -o subvolid=5 /dev/mapper/cryptroot /mnt && "
                       "bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot list")
r.check("lists snapshots from the ISO", status == 0 and "number" in out, out)
pre = [l for l in out.splitlines() if re.search(r"\bpre\b.*tree", l)]
r.check("the pre snapshot of the tree install exists", bool(pre), out)
number = pre[-1].split()[0] if pre else "0"
status, out = vm.shell(f"printf 'yes\\n' | bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot {number}; "
                       "umount /mnt; cryptsetup close cryptroot")
r.check("rolled back from the ISO", "Rolled back" in out, out)
vm.poweroff()

vm.boot_disk()
r.check("boots after the offline rollback", vm.unlock_and_wait())
status, out = vm.sudo("pacman -Q tree; ls /boot/EFI/eight")  # /boot is root-only
r.check("tree is gone, images present", "was not found" in out and "linux.efi" in out, out)
status, out = vm.ssh("systemctl --failed --no-legend | wc -l")
r.check("no failed units", out.strip() == "0", out)
vm.shutdown()
sys.exit(not r.done())
