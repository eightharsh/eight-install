#!/usr/bin/env python3
"""Dual kernel, balanced profile, SSH and DNS-over-TLS; disk safety with a
swap disk and a small disk beside the target; the installed system checked
over SSH; the captive-portal switch; eight-ssh (networks, keys, off and on);
then linux-lts removed and brought back with eight-rollback, and booted."""
import re
import subprocess
import sys
import time

from eightvm import USER_PASS, VM, Results, contains

r = Results("dual kernel, rollback")
vm = VM("dual", disks=(("vda", 40), ("vdb", 40), ("vdc", 20))).create().boot_iso()

# Disk safety: a disk with active swap and one under 32 GiB are never offered.
vm.shell("mkswap /dev/vdb >/dev/null && swapon /dev/vdb")
recovery = vm.install(kernels="both", profile="balanced", ssh=True, dot=True)
screens = open(f"{vm.dir}/iso.log", errors="replace").read()
r.check("swap disk shown as not offered", contains(screens, r"/dev/vdb.*in use: swap"))
r.check("small disk shown as not offered", contains(screens, r"/dev/vdc.*smaller than 32 GiB"))
r.check("final screen lists passed checks", contains(screens, "Installed and verified", "Boot loader and kernel images"))
status, out = vm.shell("swapon --show=NAME --noheadings; mountpoint -q /run/eight-install/root && echo still-mo''unted; ls /dev/mapper")
r.check("installer left nothing mounted or open", "still-mounted" not in out and "eight-install-root" not in out, out)
r.check("swap disk untouched", "/dev/vdb" in out, out)
vm.poweroff()

vm.boot_disk()
r.check("unlocks with the recovery key and boots", vm.unlock_and_wait(recovery))

def ok(label, command, *patterns, root=False):
    status, out = (vm.sudo if root else vm.ssh)(command)
    r.check(label, status == 0 and contains(out, *patterns), out)
    return out

ok("base marker and profile", "cat /etc/eight-base /etc/eight-profile", r"eight-install \S+ balanced", r"^balanced$")
ok("no failed units", "systemctl --failed --no-legend | wc -l", r"^0$")
ok("zswap off, zram on", "cat /sys/module/zswap/parameters/enabled; swapon --show=NAME --noheadings", r"^N$", "zram0")
ok("kernel command line", "cat /proc/cmdline", r"rd\.luks\.name=", r"rootflags=subvol=@", "zswap.enabled=0")
ok("boot entries for both kernels", "bootctl list --no-pager", "eight-linux.conf", "eight-linux-lts.conf",
   "eight-linux-fallback.conf", "eight-linux-lts-fallback.conf", root=True)
ok("balanced sysctl applied", "sysctl -n kernel.kptr_restrict fs.protected_regular net.ipv4.tcp_timestamps", r"^2$", r"^1$", root=True)
ok("firewall loaded", "nft list chain inet filter input; nft list set inet filter ssh_v4", "policy drop",
   r"saddr @ssh_v4 tcp dport 22 accept", r"elements = \{ 10\.0\.2\.0/24 \}", root=True)
ok("snapshots on @snapshots with a baseline", "findmnt -no OPTIONS /.snapshots; snapper list", "subvol=/@snapshots",
   "eight-install: fresh system", root=True)
ok("ESP copy in /", "ls /.esp-backup/EFI/eight", "linux.efi", "linux-lts.efi", root=True)
time.sleep(30)
ok("time synchronized over NTS", "chronyc -n authdata; timedatectl show -p NTPSynchronized", "NTS", "NTPSynchronized=yes", root=True)
ok("DNS over TLS", "resolvectl status", r"\+DNSOverTLS", "dns.quad9.net")
ok("captive portal mode", "eight-dns portal && resolvectl status && getent hosts archlinux.org", r"-DNSOverTLS", "archlinux", root=True)
ok("back to strict", "eight-dns strict && sleep 2 && resolvectl status && getent hosts archlinux.org", r"\+DNSOverTLS", "archlinux", root=True)
refused = subprocess.run(["ssh", "-p", str(vm.port), "-o", "PubkeyAuthentication=no", "-o", "BatchMode=yes",
                          "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "tester@127.0.0.1", "true"],
                         capture_output=True, text=True)
r.check("password login refused", refused.returncode != 0 and "publickey" in refused.stderr, refused.stderr)

# The fingerprint on the last screen is the one an SSH client is shown.
SSHOPT = ["-p", str(vm.port), "-o", "StrictHostKeyChecking=no", "-o", "UserKnownHostsFile=/dev/null", "-o", "LogLevel=ERROR"]
scan = subprocess.run(f"ssh-keyscan -t ed25519 -p {vm.port} 127.0.0.1 2>/dev/null | ssh-keygen -lf -",
                      shell=True, capture_output=True, text=True).stdout.split()
r.check("last screen shows the host key a client sees", len(scan) > 1 and contains(screens, "it must show", re.escape(scan[1])), scan)

# eight-ssh: networks through the firewall, keys, the server.
ok("eight-ssh shows what is allowed", "eight-ssh", r"10\.0\.2\.0/24", r"SHA256:", "key only", root=False)
ok("allow a network", "eight-ssh allow 192.0.2.7/24 && nft list set inet filter ssh_v4", r"10\.0\.2\.0/24, 192\.0\.2\.0/24", root=True)
status, out = vm.sudo("eight-ssh allow 300.1.2.0/24; echo exit=$?; nft list set inet filter ssh_v4")
r.check("a bad network is refused, nothing changed", "exit=1" in out and "192.0.2.0/24" in out and "not a network" in out, out)
ok("deny it again", "eight-ssh deny 192.0.2.0/24 && nft list set inet filter ssh_v4 && cat /etc/nftables.d/eight-ssh.nft",
   r"elements = \{ 10\.0\.2\.0/24 \}", root=True)
key = f"{vm.dir}/second_key"
subprocess.run(["rm", "-f", key, key + ".pub"]); subprocess.run(["ssh-keygen", "-q", "-t", "ed25519", "-N", "", "-f", key], check=True)
pub = open(key + ".pub").read().strip()
ok("add a key", f"echo y | eight-ssh add-key '{pub}'", "Keys allowed")
login = lambda: subprocess.run(["ssh", *SSHOPT, "-i", key, "-o", "IdentitiesOnly=yes", "-o", "BatchMode=yes", "tester@127.0.0.1", "true"],
                               capture_output=True, text=True).returncode
r.check("the added key logs in", login() == 0)
fp = subprocess.run(["ssh-keygen", "-lf", key + ".pub"], capture_output=True, text=True).stdout.split()[1]
ok("remove it", f"eight-ssh remove-key {fp}", "Removed")
r.check("the removed key no longer logs in", login() != 0)
ok("off and on from inside an SSH session", "eight-ssh off; systemctl is-active sshd; eight-ssh on",
   "SSH is off", r"^inactive$", "SSH is on", root=True)
ok("still reachable after on", "systemctl is-active sshd; systemctl is-enabled sshd", r"^active$", r"^enabled$")
ok("password logins on", "eight-ssh password on", "Password logins are on", root=True)
r.check("password login works when on", vm.password_login(USER_PASS))
ok("password logins off", "eight-ssh password off", "keys only", root=True)
r.check("password login refused again when off", not vm.password_login(USER_PASS))

# Remove linux-lts, then roll back to the snapshot taken before.
ok("remove linux-lts", "pacman -Rns --noconfirm linux-lts", root=True)
ok("its image and entries are gone", "ls /boot/EFI/eight; ls /boot/loader/entries",
   r"^linux\.efi$", root=True)
status, out = vm.sudo("ls /boot/EFI/eight /boot/loader/entries")
r.check("no stale linux-lts entry", "linux-lts" not in out, out)
listing = ok("eight-rollback list", "eight-rollback list", "number", root=True)
pre = [l for l in listing.splitlines() if re.search(r"\bpre\b.*linux-lts", l)]
r.check("a pre snapshot of the removal exists", bool(pre), listing)
if not pre:
    vm.shutdown(); sys.exit(not r.done())
number = pre[-1].split()[0]
ok("roll back", f"printf 'yes\\n' | eight-rollback {number}", "Rolled back", root=True)
r.check("reboots into the restored system", vm.reboot_and_wait())
ok("linux-lts is back", "pacman -Q linux-lts; ls /boot/EFI/eight; ls /boot/loader/entries", "linux-lts",
   r"linux-lts\.efi", "eight-linux-lts.conf", root=True)
ok("old root kept", "mount -o subvolid=5 /dev/mapper/cryptroot /mnt && ls /mnt; umount /mnt", r"@\.before-rollback-", root=True)
ok("boot the restored LTS kernel once", "bootctl set-oneshot eight-linux-lts.conf", root=True)
r.check("LTS kernel boots after rollback", vm.reboot_and_wait())
ok("running the LTS kernel with its modules", "uname -r; lsmod | wc -l", r"lts", r"^[1-9][0-9]+$")
vm.shutdown()
sys.exit(not r.done())
