# shellcheck shell=bash
# Network, DNS, the firewall and what SSH accepts.

# The IPv4 network of the interface with the default route, such as
# 10.0.0.0/24, to suggest for SSH.
local_network() {
    local dev cidr
    dev=$(ip -4 route show default 2>/dev/null | awk '{ print $5; exit }')
    [[ -n $dev ]] || return 0
    cidr=$(ip -4 -o addr show dev "$dev" 2>/dev/null | awk '{ print $4; exit }')
    [[ -n $cidr ]] && cidr_normalize "$cidr"
}

# Networks, separated by commas or spaces, parsed by Python's ipaddress
# module: each is printed in its normal form (host bits cleared), or the
# function fails. A /0 network, the whole internet, is refused.
cidr_normalize() {  # cidr_normalize "10.0.0.7/24, fd00::/64"
    python3 -I - "$1" <<'EOF'
import ipaddress, sys
nets = [n for n in sys.argv[1].replace(",", " ").split() if n]
if not nets:
    sys.exit(1)
for n in nets:
    if "/" not in n:
        sys.exit(1)
    try:
        net = ipaddress.ip_network(n, strict=False)
    except ValueError:
        sys.exit(1)
    if net.prefixlen == 0:
        sys.exit(1)
    print(net)
EOF
}

# Public keys as OpenSSH reads them: every line must parse, and each one's
# fingerprint is printed. The keys are public, so a scratch file is fine.
ssh_fingerprints() {  # ssh_fingerprints KEYS
    local file=/run/eight-install/keys line out
    install -m 600 /dev/null "$file"
    while IFS= read -r line; do
        [[ -z $line || $line == \#* ]] && continue
        printf '%s\n' "$line" >"$file"
        out=$(ssh-keygen -lf "$file" 2>/dev/null) || { rm -f "$file"; return 1; }
        printf '%s\n' "$out"
    done <<<"$1"
    rm -f "$file"
}

configure_network() {
    # Wired and Wi-Fi by DHCP and IPv6 router advertisements through
    # systemd-networkd; wired is preferred when both are up.
    install_file etc/systemd/network/20-wired.network 644
    network_units=(systemd-networkd.service systemd-resolved.service)
    if ((wifi)); then
        install_file etc/systemd/network/25-wireless.network 644
        network_units+=(iwd.service)
        # Wi-Fi networks joined on the ISO with iwctl carry over, readable
        # by root only, as iwd keeps them.
        local file
        install -d -m 700 "$target/var/lib/iwd"
        for file in /var/lib/iwd/*.psk /var/lib/iwd/*.8021x /var/lib/iwd/*.open; do
            [[ -f $file ]] && install -m 600 "$file" "$target/var/lib/iwd/"
        done
    fi
    configure_dns
}

# resolved never answers LLMNR or multicast DNS on the network. With
# DNS-over-TLS, every lookup goes encrypted to Quad9 and Cloudflare, and the
# network's own DNS servers are ignored; `eight-dns portal` lifts that for a
# Wi-Fi login page, and `eight-dns strict` restores it.
configure_dns() {
    install_file etc/systemd/resolved.conf.d/eight.conf 644
    ((dot)) || return 0
    install_file etc/systemd/resolved.conf.d/eight-dot.conf 644
    local network
    for network in "$target"/etc/systemd/network/*.network; do
        mkdir -p "$network.d"
        cat >"$network.d/eight-dns.conf" <<'EOF'
# eight: ignore DNS servers from DHCP and router advertisements; all names
# resolve through systemd-resolved's DNS-over-TLS servers.
[DHCPv4]
UseDNS=no

[DHCPv6]
UseDNS=no

[IPv6AcceptRA]
UseDNS=no
EOF
    done
    install_file usr/local/bin/eight-dns 755
}

# Nothing comes in except replies, ping and IPv6 neighbor discovery, DHCPv6
# replies, and SSH from the chosen networks; everything may go out. DHCPv4
# uses raw sockets, which the firewall does not see. The rules are fixed
# (rootfs/etc/nftables.conf); the networks that may reach SSH are the
# members of its ssh_v4 and ssh_v6 sets, in the file eight-ssh also writes.
# The whole is checked with nft, as the new system will read it.
configure_firewall() {
    local net
    install_file etc/nftables.conf 644
    install -d "$target/etc/nftables.d"
    {
        printf '%s\n' '# Networks that may reach SSH; written by eight-ssh (sudo eight-ssh allow/deny).'
        if ((ssh)); then
            while IFS= read -r net; do
                printf 'add element inet filter %s { %s }\n' "$([[ $net == *:* ]] && echo ssh_v6 || echo ssh_v4)" "$net"
            done <<<"$ssh_from"
        fi
    } >"$target/etc/nftables.d/eight-ssh.nft"
    nft -c -I "$target/etc" -f "$target/etc/nftables.conf" >>"$log" 2>&1 || fail 'The firewall rules do not parse.'
}

# SSH: keys only, never root. sshd keeps the first value it reads, and this
# file sorts before 99-archlinux.conf. sshd itself checks the result, with
# host keys made now so the check is real. The server is enabled only if SSH
# was chosen; eight-ssh turns it on or off later.
configure_ssh() {
    install_file etc/ssh/sshd_config.d/30-eight.conf 644
    if ((ssh_password)); then install_file etc/ssh/sshd_config.d/20-eight-password.conf 644; fi
    install_file usr/local/bin/eight-ssh 755
    chroot_run ssh-keygen -A
    chroot_run sshd -t || fail 'The SSH server configuration does not pass sshd -t.'
    # What the first connection from another computer shows, for the last screen.
    ssh_host_fp=$(ssh-keygen -lf "$target/etc/ssh/ssh_host_ed25519_key.pub" | awk '{ print $2 }')
}
