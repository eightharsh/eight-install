# eight-install

A small, opinionated Arch Linux foundation by eightharsh: one disk, encrypted, recoverable and hardened, ready for eight's desktop installer. Not a distribution and not a general-purpose installer; every package, service and setting has a purpose.

Adapted from [easy-arch](https://github.com/classy-giraffe/easy-arch) (Apache License 2.0); see [NOTICE](NOTICE). The screens use [gum](https://github.com/charmbracelet/gum), installed on the ISO when the script starts, in the eight palette under the "eight" logo; the layout takes after [Omarchy](https://github.com/basecamp/omarchy)'s installer.

## Use

Boot the [Arch ISO](https://archlinux.org/download/) **in UEFI mode** (Secure Boot off, or in setup mode), connect to the network (`iwctl` for Wi-Fi), then:

```sh
bash <(curl -fsSL https://raw.githubusercontent.com/eightharsh/eight-install/main/install.sh)
```

Or download it and read it first:

```sh
curl -fsSLO https://raw.githubusercontent.com/eightharsh/eight-install/main/install.sh
less install.sh
bash install.sh
```

### From another computer

The Arch ISO runs an SSH server, so the install can run from another computer's terminal, with copy and paste (handy for pasting an SSH key). On the ISO, give root a password for this session only and note the address:

```sh
passwd
ip -4 addr
```

Then, on the other computer: `ssh root@ADDRESS` (the ISO's host key changes every boot, so add `-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null`), and run the command above.

### The questions

One question per screen: keyboard, disk, disk passphrase (and TRIM, on SSDs), kernels, host name, your user and password, a separate root password, language and time zone, SSH (off by default), private DNS, security profile, and Secure Boot where the firmware supports it. The disk list shows model, size, serial and path, and lists the disks it will not touch with the reason. Nothing is written until you confirm the summary by typing the disk's name.

During the install, the recovery key is shown right after it is created and must be confirmed before anything else happens. The install ends only after the new system passes verification; the last screen lists every check.

## What you get

| | |
|---|---|
| Disk | GPT: 2 GiB EFI, then LUKS2 (Argon2id) with a passphrase and a recovery key; TRIM through LUKS on SSDs if chosen |
| Filesystem | Btrfs `noatime,compress=zstd:3`, subvolumes `@` `@home` `@log` `@pkg` `@snapshots`, mounted by name |
| Boot | systemd-boot; unified kernel images for linux and linux-lts (default) with all-drivers recovery images; optional Secure Boot with your own keys (sbctl), re-signed on every update |
| Recovery | snapper + snap-pac (snapshots before and after every pacman change, a baseline after install), boot files kept inside every snapshot, `eight-rollback` from the running system or the Arch ISO, monthly Btrfs scrub |
| Security | balanced (default) or hardened profile, nftables default-deny, key-only SSH without root, no empty passwords, persistent faillock |
| Network | systemd-networkd, iwd (with Wi-Fi hardware), systemd-resolved without LLMNR/mDNS, optional DNS-over-TLS with `eight-dns portal`/`strict` for captive portals |
| Time | chrony with NTS from three operators, two must agree |
| Upkeep | zram (zswap off), journal limited to 200 MB, reflector by mirror quality, paccache, kernel-modules-hook |
| Packages | `base linux-firmware` and the kernels, microcode, `btrfs-progs sudo nano man-db git python openssh chrony nftables reflector pacman-contrib zram-generator kernel-modules-hook snapper snap-pac systemd-ukify`, plus `iwd`, `sbctl`, `terminus-font` and VM guest tools when needed |

It writes `/etc/eight-base`, which eight's desktop installer checks for, and keeps its log in `/var/log/eight-install.log` (no secrets).

## After the first boot

1. Back up the LUKS header to a USB stick, as the last screen shows (`cryptsetup luksHeaderBackup /dev/disk/by-uuid/...`).
2. With Secure Boot chosen but not enrolled: put the firmware in setup mode, then `sudo sbctl enroll-keys -m`, then turn Secure Boot on.
3. Install eight's desktop: `git clone https://github.com/eightharsh/eight-desktop ~/eight && ~/eight/setup`.

## SSH

Off unless chosen during the install. When on, a login needs all three: a connection from an allowed network (the firewall drops the rest), a user other than root, and a way to prove it is you, chosen at the install:

- **a key** (recommended): a GitHub account's public keys, a pasted key, or none yet: then SSH stays off until `eight-ssh add-key` and `sudo eight-ssh on`. Passwords never work.
- **a key or your password** (the key can come later), or **your password only**: no key needed, which suits a setup without GitHub or a key. A password can be guessed, so it is tried only from the allowed networks, and three wrong ones lock the account for ten minutes (pam_faillock).
 The last screen shows the fingerprint the first connection must match.

`eight-ssh` changes it later, the same way:

```sh
eight-ssh                                # what is allowed now, and this computer's fingerprint
eight-ssh add-key ~/key.pub              # or a pasted key, or https://github.com/NAME.keys (any https address)
eight-ssh remove-key SHA256:...
sudo eight-ssh allow                     # this network; or: sudo eight-ssh allow 192.168.1.0/24 fd00::/64
sudo eight-ssh deny 192.168.1.0/24
sudo eight-ssh password on              # also accept your password; off: keys only
sudo eight-ssh on                        # needs a key and a network first
sudo eight-ssh off
```

Without a GitHub account: choose password logins, paste the key during the install from another computer (above), or leave SSH off and use `eight-ssh add-key` or `sudo eight-ssh password on`, then `sudo eight-ssh on`, after the first boot.

## When an update goes wrong

```sh
eight-rollback list          # snapshots: number, type, date, description
sudo eight-rollback NUMBER   # back to that snapshot, with matching boot files; then reboot
```

If the system does not start, boot the other kernel or its recovery entry from the boot menu; if none starts, from the Arch ISO:

```sh
cryptsetup open /dev/disk/by-uuid/LUKS-UUID cryptroot
mount -o subvolid=5 /dev/mapper/cryptroot /mnt
bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot list
bash /mnt/@/usr/local/bin/eight-rollback --offline /dev/mapper/cryptroot NUMBER
```

The replaced system is kept as `@.before-rollback-TIME` until you delete it. Snapshots are on the same disk: they are not backups.

## Source

The folders mirror where their files end up: `rootfs/etc/chrony.conf` is the new system's `/etc/chrony.conf`.

| | |
|---|---|
| `main.sh` | the flow: questions, the install steps, verification |
| `lib/` | one module per step: common, ui, preflight, disk, encryption, filesystem, packages, network, security, boot, recovery, accounts, verify, prompts |
| `rootfs/` | every fixed file written to the new system, at the same path: `usr/local/bin/eight-*` (rollback, ESP copy, boot entries, DNS switch, SSH), and under `etc/` the firewall, network, DNS, SSH, time, zram, journal, mirror, snapper, pacman hook, sysctl and module files. `etc/sysctl.d/91-eight-hardened.conf` and `etc/modprobe.d/91-eight-hardened.conf` are installed only with the hardened profile |
| `profiles/` | fragments added to generated files: each profile's kernel parameters, and the hardened `/dev/shm` fstab line |
| `install.sh` | everything above in one file, made by `./build.sh` (`./build.sh --check` confirms it is current) |
| `tests/unit` | `bash tests/unit/run.sh`: disk selection, networks, names, kernel command lines |
| `tests/qemu` | `bash tests/qemu/run.sh test_*.py`: full installs in UEFI VMs (QEMU, OVMF, pexpect), on disk images only |

Files written with values from your answers (host name, locale, fstab, the networks allowed to reach SSH, boot entries, the mkinitcpio presets) are made in `lib/`, next to the step that asks for them.
# eight-install
