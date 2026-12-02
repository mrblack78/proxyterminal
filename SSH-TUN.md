# Terminal przez `ssh -w` (VPN warstwy 3) – instrukcja

`ssh -w` tworzy po obu stronach połączenia urządzenie `tunN` i przesyła przez SSH
**surowe pakiety IP**. Dzięki temu przez tunel idzie wszystko: TCP, UDP, ICMP,
`nmap -sS`/`-sU`/`-O`, DNS po UDP – w przeciwieństwie do `ssh -D` / proxychains,
które obsługują tylko TCP.

Koszt: po stronie **serwera** potrzebny jest root (konfiguracja sshd, adres na tun,
przekazywanie pakietów i NAT). Po stronie **klienta** – sudo (tun + routing).

Przykładowe adresy używane niżej (można zmienić zmiennymi `PT_TUN_LOCAL` / `PT_TUN_PEER`):

| Strona  | Urządzenie | Adres       |
|---------|------------|-------------|
| klient  | `tun10`    | `10.99.0.2` |
| serwer  | `tun0`     | `10.99.0.1` |

---

## 1. Serwer (jednorazowo, jako root)

### 1.1. Zezwól na tunele w sshd

`/etc/ssh/sshd_config`:

```
PermitTunnel point-to-point
# tylko jesli logujesz sie jako root:
PermitRootLogin prohibit-password
```

```bash
systemctl restart ssh        # (lub sshd)
```

### 1.2. Utwórz trwałe urządzenie tun z gotowym adresem

Trwałe urządzenie (`ip tuntap add`) **zachowuje adres i stan UP** między połączeniami –
ssh tylko się do niego podłącza. Dzięki temu nie trzeba nic robić na serwerze przy
każdym połączeniu, a do tunelu może się podłączyć zwykły użytkownik (nie root).

```bash
USER_SSH=user          # uzytkownik, ktory bedzie sie laczyl (lub root)
ip tuntap add dev tun0 mode tun user "$USER_SSH"
ip addr add 10.99.0.1 peer 10.99.0.2 dev tun0
ip link set tun0 up
```

### 1.3. Przekazywanie pakietów i NAT (wyjście klienta do internetu przez serwer)

```bash
sysctl -w net.ipv4.ip_forward=1
WAN=$(ip route get 1.1.1.1 | grep -oP 'dev \K\S+')     # np. eth0 / ens3

# iptables:
iptables -t nat -A POSTROUTING -s 10.99.0.2/32 -o "$WAN" -j MASQUERADE
# jesli FORWARD ma polityke DROP (np. Docker/ufw), dodatkowo:
iptables -A FORWARD -i tun0 -o "$WAN" -j ACCEPT
iptables -A FORWARD -i "$WAN" -o tun0 -m state --state RELATED,ESTABLISHED -j ACCEPT

# albo nftables:
nft add table ip ptnat
nft 'add chain ip ptnat post { type nat hook postrouting priority 100 ; }'
nft add rule ip ptnat post ip saddr 10.99.0.2 oifname "$WAN" masquerade
```

### 1.4. (Opcjonalnie) trwałość po restarcie serwera

`/etc/sysctl.d/99-ssh-tun.conf`:

```
net.ipv4.ip_forward=1
```

`/etc/systemd/system/ssh-tun0.service`:

```ini
[Unit]
Description=Trwale urzadzenie tun0 dla ssh -w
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
  iptables -t nat -A POSTROUTING -s 10.99.0.2/32 -o $WAN -j MASQUERADE'
ExecStop=/sbin/ip tuntap del dev tun0 mode tun

[Install]
WantedBy=multi-user.target
```

```bash
systemctl daemon-reload && systemctl enable --now ssh-tun0
```

---

## 2. Klient – automatycznie (`proxyterminal.sh --ssh-tun`)

```bash
./proxyterminal.sh --ssh-tun user@serwer                 # tun0 na serwerze
./proxyterminal.sh --ssh-tun root@serwer --ssh-tun-remote 1 # tun1 na serwerze
./proxyterminal.sh --ssh-tun user@serwer --ssh-opts "-p 2222 -i ~/.ssh/vps"
PT_DNS=9.9.9.9 ./proxyterminal.sh --ssh-tun user@serwer
```

Co robi skrypt:

1. tworzy namespace `ptPID` i trwałe `tun10` (lub kolejny wolny numer) należące do Ciebie,
2. uruchamia **jako Ty** (Twoje klucze / ssh-agent) `ssh -f -N -w 10:0 -o Tunnel=point-to-point`
   w głównym namespace – samo połączenie SSH idzie zwykłą siecią,
3. czeka, aż ssh podłączy się do `tun10`, i przenosi urządzenie do namespace,
4. w namespace: `10.99.0.2 peer 10.99.0.1`, `default via 10.99.0.1`, `resolv.conf → PT_DNS`,
5. sprawdza `ping 10.99.0.1` i `ping 1.1.1.1` (diagnoza konfiguracji serwera),
6. otwiera powłokę – **cały** ruch IP z niej (i z `sudo` w niej) idzie przez serwer,
7. po `exit`: zamyka ssh, usuwa tun, namespace i pliki tymczasowe.

W terminalu: `proxy-status`, `proxy-check`, `proxy-ip`, `proxy-help`.

---

## 3. Klient – ręcznie

### 3.1. Wariant A: tylko jeden terminal (namespace) – to samo co robi skrypt

```bash
NS=sshvpn
SERWER=user@serwer

# namespace + DNS dla niego
sudo ip netns add $NS
sudo ip -n $NS link set lo up
sudo mkdir -p /etc/netns/$NS
echo 'nameserver 1.1.1.1' | sudo tee /etc/netns/$NS/resolv.conf

# trwale tun nalezace do Ciebie -> ssh nie potrzebuje roota
sudo ip tuntap add dev tun10 mode tun user "$USER"

# tunel (ssh dziala w GLOWNYM namespace, wiec samo polaczenie idzie normalna siecia)
ssh -f -N -w 10:0 -o Tunnel=point-to-point -o ExitOnForwardFailure=yes \
    -o ServerAliveInterval=30 -M -S /tmp/sshvpn.ctl $SERWER

# przeniesienie podlaczonego tun do namespace + adres i routing
sudo ip link set tun10 netns $NS
sudo ip -n $NS addr add 10.99.0.2 peer 10.99.0.1 dev tun10
sudo ip -n $NS link set tun10 up
sudo ip -n $NS route add default via 10.99.0.1 dev tun10

# test i powloka jako Ty
sudo ip netns exec $NS ping -c1 10.99.0.1
sudo ip netns exec $NS sudo -u "$USER" -i bash
```

Sprzątanie:

```bash
ssh -S /tmp/sshvpn.ctl -O exit $SERWER
sudo ip netns exec $NS ip tuntap del dev tun10 mode tun
sudo ip netns del $NS
sudo rm -rf /etc/netns/$NS
```

### 3.2. Wariant B: cały system przez tunel (bez namespace)

Uwaga: zmienia domyślną trasę **całego** komputera.

```bash
SERWER_HOST=serwer.example.com
SERWER_IP=$(getent ahostsv4 $SERWER_HOST | awk '{print $1; exit}')
GW=$(ip route show default | awk '{print $3; exit}')
DEV=$(ip route show default | awk '{print $5; exit}')

sudo ip tuntap add dev tun10 mode tun user "$USER"
ssh -f -N -w 10:0 -o Tunnel=point-to-point -o ExitOnForwardFailure=yes \
    -M -S /tmp/sshvpn.ctl user@$SERWER_HOST

sudo ip addr add 10.99.0.2 peer 10.99.0.1 dev tun10
sudo ip link set tun10 up

# NAJWAZNIEJSZE: trasa do samego serwera SSH przez stara brame,
# inaczej pakiety tunelu wpadna do tunelu (petla) i polaczenie padnie
sudo ip route add $SERWER_IP/32 via $GW dev $DEV
sudo ip route replace default via 10.99.0.1 dev tun10

# DNS (opcjonalnie): ustaw /etc/resolv.conf na publiczny serwer DNS
```

Przywrócenie:

```bash
sudo ip route replace default via $GW dev $DEV
sudo ip route del $SERWER_IP/32
ssh -S /tmp/sshvpn.ctl -O exit user@$SERWER_HOST
sudo ip tuntap del dev tun10 mode tun
```

---

## 4. Rozwiązywanie problemów

| Objaw | Przyczyna / rozwiązanie |
|---|---|
| `Tunnel forwarding failed` / `channel 0: open failed` | Brak `PermitTunnel` w sshd albo brak uprawnień do `tunN` na serwerze (zwykły użytkownik → utwórz `tun0 ... user <ty>`, pkt 1.2). |
| ssh nie podłącza się do `tun10` lokalnie | Urządzenie musi być typu `tun` bez `pi` (domyślne w `ip tuntap add`) i należeć do Ciebie. |
| `ping 10.99.0.1` nie odpowiada | Na serwerze brak adresu / `tun0` jest DOWN (pkt 1.2). Sprawdź `ip addr show tun0` na serwerze. |
| `ping 10.99.0.1` działa, `ping 1.1.1.1` nie | Brak `ip_forward=1` lub MASQUERADE / FORWARD na serwerze (pkt 1.3). |
| Działa IP, nie działają nazwy | DNS: sprawdź `cat /etc/resolv.conf` w terminalu (powinien być `PT_DNS`), port 53/UDP na serwerze nie może być blokowany. |
| Wolne/zrywające się połączenia | TCP-po-TCP: przy stratach pakietów spada wydajność – to cecha `ssh -w`. Zmniejsz MTU: `ip -n <ns> link set tun10 mtu 1300`. |
