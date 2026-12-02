# Terminal via `ssh -w` (layer-3 VPN) – guide

`ssh -w` creates a `tunN` device on both ends of the connection and carries
**raw IP packets** over SSH. As a result everything goes through the tunnel: TCP, UDP, ICMP,
`nmap -sS`/`-sU`/`-O`, DNS over UDP – unlike `ssh -D` / proxychains,
which only handle TCP.

The cost: the **server** side requires root (sshd configuration, tun address,
packet forwarding and NAT). The **client** side requires sudo (tun + routing).

Example addresses used below (can be changed with the `PT_TUN_LOCAL` / `PT_TUN_PEER` variables):

| Side    | Device  | Address     |
|---------|---------|-------------|
| client  | `tun10` | `10.99.0.2` |
| server  | `tun0`  | `10.99.0.1` |

### Where the tun devices live

```
   Kali (client)                                   Server
┌──────────────────────┐      SSH connection  ┌──────────────────────┐
│ namespace ptXXXX     │ ═══════════════════> │                      │
│   tun10  10.99.0.2   │ <══ IP packets ════> │  tun0  10.99.0.1     │──> internet (NAT)
└──────────────────────┘                      └──────────────────────┘
  created by the SCRIPT automatically            created by YOU (as root)
```

- **Server – `tun0`:** you create it once, as root, in the server's main network namespace,
  owned by the user you log in with (section 1.2).
- **Client – `tun10`:** `proxyterminal.sh --ssh-tun` creates it, attaches ssh to it,
  moves it into a private namespace and removes it on `exit`. Nothing to do by hand.
- The numbers in `ssh -w 10:0` are **local : remote** device numbers. `--ssh-tun-remote N`
  must match the `tunN` you created on the server.

---

## 1. Server (one-time, as root)

### 1.0. Prerequisites

**TUN support.** Check that the kernel/virtualization allows tun devices:

```bash
ls -l /dev/net/tun                              # must exist (crw-rw-rw- ... 10, 200)
modprobe tun 2>/dev/null; ip tuntap add dev tuntest mode tun && ip tuntap del dev tuntest mode tun && echo TUN_OK
```

If this fails on a VPS based on **OpenVZ / LXC / Virtuozzo**, TUN is disabled by the provider –
enable "TUN/TAP" in the VPS control panel or ask support. KVM / Xen / dedicated servers
normally support it out of the box. Without TUN, `--ssh-tun` cannot work (use `--ssh` instead).

**Key-based login.** `PermitRootLogin prohibit-password` (below) forbids root logins with a
password, so install your key **first** (from the client):

```bash
ssh-keygen -t ed25519            # if you do not have a key yet
ssh-copy-id root@server          # or user@server
ssh root@server true             # must log in without a password prompt
```

### 1.1. Allow tunnels in sshd

`/etc/ssh/sshd_config`:

```
PermitTunnel point-to-point
# only if you log in as root:
PermitRootLogin prohibit-password
```

Validate the config **before** restarting – a broken file can lock you out:

```bash
sshd -t && systemctl restart ssh        # RHEL/Alma/Rocky: systemctl restart sshd
```

Keep your current SSH session open while doing this and test logging in from a second one.

Check that nothing overrides the setting – `DisableForwarding yes` (global or inside a `Match`
block) disables tunnels even when `PermitTunnel` is set, and a `Match User/Group` block may set
`PermitTunnel no` for your account. The effective values for your user:

```bash
sshd -T -C user=root,host=client,addr=127.0.0.1 | grep -Ei 'permittunnel|disableforwarding'
# expected: permittunnel point-to-point (or yes), disableforwarding no
```

### 1.2. Create a persistent tun device with its address

A persistent device (`ip tuntap add`) **keeps its address and UP state between connections** –
ssh just attaches to it. This means nothing has to be done on the server for each connection,
and a regular user (not only root) can attach to the tunnel.

```bash
USER_SSH=user             # the user that will connect (or root)
ip tuntap add dev tun0 mode tun user "$USER_SSH"
ip addr add 10.99.0.1 peer 10.99.0.2 dev tun0
ip link set tun0 up
```

`user "$USER_SSH"` must be the account you log in with – ssh opens the device with that user's
permissions. If `tun0` is already taken (e.g. by OpenVPN), create `tun1` and connect with
`--ssh-tun-remote 1`.

### 1.3. Packet forwarding and NAT (client reaches the internet via the server)

```bash
sysctl -w net.ipv4.ip_forward=1
WAN=$(ip route get 1.1.1.1 | grep -oP 'dev \K\S+')     # e.g. eth0 / ens3

# iptables:
iptables -t nat -A POSTROUTING -s 10.99.0.2/32 -o "$WAN" -j MASQUERADE
# if the FORWARD chain has a DROP policy (e.g. Docker/ufw), also:
iptables -A FORWARD -i tun0 -o "$WAN" -j ACCEPT
iptables -A FORWARD -i "$WAN" -o tun0 -m state --state RELATED,ESTABLISHED -j ACCEPT

# or nftables:
nft add table ip ptnat
nft 'add chain ip ptnat post { type nat hook postrouting priority 100 ; }'
nft add rule ip ptnat post ip saddr 10.99.0.2 oifname "$WAN" masquerade

# or firewalld (common on RHEL/Alma/Rocky):
firewall-cmd --permanent --zone=trusted --add-interface=tun0
firewall-cmd --permanent --add-masquerade
firewall-cmd --reload
```

### 1.4. (Optional) persistence across server reboots

`/etc/sysctl.d/99-ssh-tun.conf`:

```
net.ipv4.ip_forward=1
```

`/etc/systemd/system/ssh-tun0.service`:

```ini
[Unit]
Description=Persistent tun0 device for ssh -w
After=network-online.target
Wants=network-online.target

[Service]
Type=oneshot
RemainAfterExit=yes
Environment=USER_SSH=user
ExecStart=/bin/sh -c 'ip tuntap add dev tun0 mode tun user $USER_SSH; \
  ip addr add 10.99.0.1 peer 10.99.0.2 dev tun0; ip link set tun0 up; \
  WAN=$(ip route get 1.1.1.1 | grep -oP "dev \\K\\S+"); \
  iptables -t nat -C POSTROUTING -s 10.99.0.2/32 -o $WAN -j MASQUERADE 2>/dev/null || \
  iptables -t nat -A POSTROUTING -s 10.99.0.2/32 -o $WAN -j MASQUERADE; \
  iptables -C FORWARD -i tun0 -o $WAN -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD -i tun0 -o $WAN -j ACCEPT; \
  iptables -C FORWARD -i $WAN -o tun0 -m state --state RELATED,ESTABLISHED -j ACCEPT 2>/dev/null || \
  iptables -I FORWARD -i $WAN -o tun0 -m state --state RELATED,ESTABLISHED -j ACCEPT'
ExecStop=/sbin/ip tuntap del dev tun0 mode tun

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload && systemctl enable --now ssh-tun0
```

The unit uses iptables. If the server uses **firewalld**, its `--permanent` rules from 1.3 already
survive reboots – remove the iptables lines from `ExecStart` and keep only the `ip ...` commands.
With **nftables**, rules added by hand are lost on reboot – put them into `/etc/nftables.conf`
(and `systemctl enable nftables`).

### 1.5. Verify on the server

```bash
ip addr show tun0                 # expect: 10.99.0.1 peer 10.99.0.2, state UP
sysctl net.ipv4.ip_forward        # = 1
iptables -t nat -S POSTROUTING    # MASQUERADE rule for 10.99.0.2 present
```

### 1.6. Regular user instead of root (recommended)

The tunnel does not require logging in as root – a regular account works and lets you keep
root logins over SSH disabled. The server is still **configured** as root (sections 1.0–1.5),
only the **connecting** account changes.

Section 1.2 with a regular user:

```bash
USER_SSH=jan                           # your regular login on the server
ip tuntap add dev tun0 mode tun user "$USER_SSH"
ip addr add 10.99.0.1 peer 10.99.0.2 dev tun0
ip link set tun0 up

ip -d link show tun0 | grep -o 'user [^ ]*'     # expect: user jan
```

Changes in the other steps:

| Step | With a regular user |
|---|---|
| 1.0 key login | `ssh-copy-id jan@server` |
| 1.1 sshd | `PermitRootLogin prohibit-password` is not needed – `PermitTunnel point-to-point` is enough. Check: `sshd -T -C user=jan,host=x,addr=127.0.0.1 \| grep -Ei 'permittunnel\|disableforwarding'` |
| 1.4 systemd unit | `Environment=USER_SSH=jan` |
| client | `./proxyterminal.sh --ssh-tun jan@server` |

Important:

- **`tun0` must exist before you connect.** When root connects, sshd creates a missing tun device
  itself; for a regular user it only attaches to an existing one. Hence the systemd unit (1.4) is
  required here – without it `tun0` disappears after a reboot and connections fail until you
  repeat section 1.2.
- Only the device owner can attach to it. For several people you can use a group instead
  (`ip tuntap add dev tun0 mode tun group vpnusers`), but members then share one device and
  cannot be connected at the same time. For simultaneous users create separate devices
  (`tun1`, `tun2`, … with their own addresses, e.g. `10.99.1.1 peer 10.99.1.2`) and connect with
  `--ssh-tun-remote N` plus matching `PT_TUN_LOCAL` / `PT_TUN_PEER`.

---

## 2. Client – automatic (`proxyterminal.sh --ssh-tun`)

```bash
./proxyterminal.sh --ssh-tun user@server                    # tun0 on the server
./proxyterminal.sh --ssh-tun root@server --ssh-tun-remote 1 # tun1 on the server
./proxyterminal.sh --ssh-tun user@server --ssh-port 2222             # sshd on port 2222
./proxyterminal.sh --ssh-tun user@server --ssh-port 2222 --ssh-opts "-i ~/.ssh/vps"
PT_DNS=9.9.9.9 ./proxyterminal.sh --ssh-tun user@server
```

What the script does:

1. creates the namespace `ptPID` and a persistent `tun10` (or the next free number) owned by you,
2. runs **as you** (your keys / ssh-agent) `ssh -f -N -w 10:0 -o Tunnel=point-to-point`
   in the main namespace – the SSH connection itself uses the regular network,
3. waits until ssh attaches to `tun10`, then moves the device into the namespace,
4. inside the namespace: `10.99.0.2 peer 10.99.0.1`, `default via 10.99.0.1`, `resolv.conf → PT_DNS`,
5. checks `ping 10.99.0.1` and `ping 1.1.1.1` (diagnoses the server configuration),
6. opens a shell – **all** IP traffic from it (and from `sudo` inside it) goes via the server,
7. on `exit`: closes ssh, removes the tun device, the namespace and temporary files.

Inside the terminal: `proxy-status`, `proxy-check`, `proxy-ip`, `proxy-help`.

---

## 3. Client – manual setup

### 3.1. Option A: a single terminal only (namespace) – same as the script does

```bash
NS=sshvpn
SERVER=user@server

# namespace + its DNS
sudo ip netns add $NS
sudo ip -n $NS link set lo up
sudo mkdir -p /etc/netns/$NS
echo 'nameserver 1.1.1.1' | sudo tee /etc/netns/$NS/resolv.conf

# persistent tun owned by you -> ssh does not need root
sudo ip tuntap add dev tun10 mode tun user "$USER"

# tunnel (ssh runs in the MAIN namespace, so the connection itself uses the normal network)
ssh -f -N -w 10:0 -o Tunnel=point-to-point -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 -M -S /tmp/sshvpn.ctl $SERVER

# move the attached tun into the namespace + address and routing
sudo ip link set tun10 netns $NS
sudo ip -n $NS addr add 10.99.0.2 peer 10.99.0.1 dev tun10
sudo ip -n $NS link set tun10 up
sudo ip -n $NS route add default via 10.99.0.1 dev tun10

# test and a shell as yourself
sudo ip netns exec $NS ping -c1 10.99.0.1
sudo ip netns exec $NS sudo -u "$USER" -i bash
```

Cleanup:

```bash
ssh -S /tmp/sshvpn.ctl -O exit $SERVER
sudo ip netns exec $NS ip tuntap del dev tun10 mode tun
sudo ip netns del $NS
sudo rm -rf /etc/netns/$NS
```

### 3.2. Option B: the whole system via the tunnel (no namespace)

Note: this changes the default route of the **entire** machine.

```bash
SERVER_HOST=server.example.com
SERVER_IP=$(getent ahostsv4 $SERVER_HOST | awk '{print $1; exit}')
GW=$(ip route show default | awk '{print $3; exit}')
DEV=$(ip route show default | awk '{print $5; exit}')

sudo ip tuntap add dev tun10 mode tun user "$USER"
ssh -f -N -w 10:0 -o Tunnel=point-to-point -o ExitOnForwardFailure=yes \
    -M -S /tmp/sshvpn.ctl user@$SERVER_HOST

sudo ip addr add 10.99.0.2 peer 10.99.0.1 dev tun10
sudo ip link set tun10 up

# MOST IMPORTANT: a route to the SSH server itself via the old gateway,
# otherwise the tunnel's own packets enter the tunnel (loop) and the connection drops
sudo ip route add $SERVER_IP/32 via $GW dev $DEV
sudo ip route replace default via 10.99.0.1 dev tun10

# DNS (optional): point /etc/resolv.conf to a public DNS server
```

Restore:

```bash
sudo ip route replace default via $GW dev $DEV
sudo ip route del $SERVER_IP/32
ssh -S /tmp/sshvpn.ctl -O exit user@$SERVER_HOST
sudo ip tuntap del dev tun10 mode tun
```

---

## 4. Troubleshooting

| Symptom | Cause / fix |
|---|---|
| `Tunnel forwarding failed` / `channel 0: open failed` | `PermitTunnel` missing or overridden (`DisableForwarding`, `Match` block – section 1.1), no permission to `tunN` on the server (regular user → create `tun0 ... user <you>`, section 1.2), or no TUN support on the VPS (section 1.0). |
| `Permission denied (publickey)` as root | `PermitRootLogin prohibit-password` requires a key – install it with `ssh-copy-id` first (section 1.0). |
| ssh does not attach to the local `tun10` | The device must be of type `tun` without `pi` (the default for `ip tuntap add`) and owned by you. |
| `ping 10.99.0.1` gets no reply | No address on the server / `tun0` is DOWN (section 1.2). Check `ip addr show tun0` on the server. |
| `ping 10.99.0.1` works, `ping 1.1.1.1` does not | Missing `ip_forward=1`, MASQUERADE, or FORWARD rules on the server (section 1.3). |
| IP works, names do not resolve | DNS: check `cat /etc/resolv.conf` inside the terminal (should be `PT_DNS`); port 53/UDP must not be blocked on the server. |
| Slow / dropping connections | TCP-over-TCP: throughput suffers on packet loss – inherent to `ssh -w`. Lower the MTU: `ip -n <ns> link set tun10 mtu 1300`. |
