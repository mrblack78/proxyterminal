#!/usr/bin/env bash
# proxyterminal - interaktywna powloka bash, w ktorej KAZDA uruchomiona komenda
# idzie przez proxy (proxychains4 / tunel SSH).
#
# Uzycie:
#   proxyterminal.sh [-f plik.conf] [-q] [-c "komenda"] [--strict] [--ssh CEL [--ssh-chain]]
#   proxyterminal.sh --ssh-tun CEL [--ssh-tun-remote N]
#   proxyterminal.sh --check-deps
#
#   -f              plik konfiguracyjny proxychains (domyslnie jak proxychains4:
#                   $PROXYCHAINS_CONF_FILE, ./proxychains.conf, ~/.proxychains/proxychains.conf,
#                   /etc/proxychains4.conf, /etc/proxychains.conf)
#   -q              tryb cichy proxychains
#   -c CMD          wykonaj jedna komende i zakoncz (tryb domyslny)
#   --strict        namespace + tun2socks: TCP z KAZDEGO programu (tez Go) przez proxy (sudo)
#   --ssh CEL       tunel `ssh -D` (SOCKS5) jako proxy; CEL = user@host (dziala z --strict)
#   --ssh-chain     z --ssh: tunel SSH jako PIERWSZE ogniwo przed lancuchem z pliku .conf
#   --ssh-opts STR  dodatkowe opcje ssh, np. "-p 2222 -i ~/.ssh/klucz"
#   --ssh-tun CEL   VPN warstwy 3 przez `ssh -w` w osobnym namespace: TCP+UDP+ICMP (sudo,
#                   po stronie serwera: root/PermitTunnel - instrukcja w SSH-TUN.md)
#   --ssh-tun-remote N  numer urzadzenia tunN na serwerze (domyslnie 0)
#   --check-deps    sprawdz zaleznosci trybow --strict i --ssh-tun
#
# Zmienne: PT_DNS (DNS w namespace, domyslnie 1.1.1.1), PT_TUN2SOCKS (sciezka tun2socks),
#          PT_TUN_LOCAL / PT_TUN_PEER (adresy --ssh-tun, domyslnie 10.99.0.2 / 10.99.0.1)
set -euo pipefail

SELF=$(readlink -f "${BASH_SOURCE[0]}")
CONF="" QUIET=0 CMD=""
STRICT=0 STRICT_ROOT=0 CHECK_ONLY=0
SSH_TARGET="" SSH_CHAIN=0 SSH_OPTS_STR="${PT_SSH_OPTS:-}"
SSHTUN_TARGET="" SSHTUN_ROOT=0 SSHTUN_REMOTE="${PT_TUN_REMOTE_N:-0}"

# --- 0. Argumenty ------------------------------------------------------------
ARGS=()
while (( $# )); do
  case "$1" in
    --strict)          STRICT=1 ;;
    --strict-root)     STRICT=1; STRICT_ROOT=1 ;;          # wewnetrzne (po sudo)
    --check-deps)      CHECK_ONLY=1 ;;
    --ssh)             SSH_TARGET="${2:?--ssh wymaga celu user@host}"; shift ;;
    --ssh-chain)       SSH_CHAIN=1 ;;
    --ssh-opts)        SSH_OPTS_STR="${2:?--ssh-opts wymaga wartosci}"; shift ;;
    --ssh-tun)         SSHTUN_TARGET="${2:?--ssh-tun wymaga celu user@host}"; shift ;;
    --ssh-tun-root)    SSHTUN_TARGET="${2:?}"; SSHTUN_ROOT=1; shift ;;   # wewnetrzne
    --ssh-tun-remote)  SSHTUN_REMOTE="${2:?}"; shift ;;
    --help)            ARGS+=("-h") ;;
    *)                 ARGS+=("$1") ;;
  esac
  shift
done
set -- "${ARGS[@]+"${ARGS[@]}"}"

while getopts ":f:qc:h" opt; do
  case "$opt" in
    f) CONF="$OPTARG" ;;
    q) QUIET=1 ;;
    c) CMD="$OPTARG" ;;
    h) sed -n '2,25p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Nieznana opcja. Uzyj -h." >&2; exit 1 ;;
  esac
done
read -r -a SSH_OPTS <<<"$SSH_OPTS_STR" || true

if [[ -n "$SSHTUN_TARGET" && ( $STRICT -eq 1 || -n "$SSH_TARGET" ) ]]; then
  echo "[!] --ssh-tun nie laczy sie z --strict ani --ssh (to osobny tryb VPN)." >&2; exit 1
fi
[[ $SSH_CHAIN -eq 1 && -z "$SSH_TARGET" ]] && { echo "[!] --ssh-chain wymaga --ssh" >&2; exit 1; }
[[ "$SSHTUN_REMOTE" =~ ^[0-9]+$ ]] || { echo "[!] --ssh-tun-remote musi byc liczba" >&2; exit 1; }

# --- 1. Biblioteka libproxychains -------------------------------------------
find_lib() {
  local c
  for c in \
    /usr/lib/"$(uname -m)"-linux-gnu/libproxychains.so.4 \
    /usr/lib/x86_64-linux-gnu/libproxychains.so.4 \
    /usr/lib/aarch64-linux-gnu/libproxychains.so.4 \
    /usr/lib/i386-linux-gnu/libproxychains.so.4 \
    /usr/lib/libproxychains4.so \
    /usr/local/lib/libproxychains4.so \
    /usr/lib/libproxychains.so.4; do
    [[ -f "$c" ]] && { echo "$c"; return 0; }
  done
  c=$(ldconfig -p 2>/dev/null | awk '/libproxychains/ {print $NF; exit}')
  [[ -n "$c" && -f "$c" ]] && { echo "$c"; return 0; }
  return 1
}
LIB=$(find_lib) || LIB=""
if [[ -z "$LIB" && -z "$SSHTUN_TARGET" ]]; then
  echo "[!] Nie znaleziono libproxychains. Zainstaluj: sudo apt install proxychains4" >&2
  exit 1
fi

# --- 2. Plik konfiguracyjny (ta sama kolejnosc co proxychains4) --------------
if [[ -z "$CONF" ]]; then
  for c in \
    "${PROXYCHAINS_CONF_FILE:-}" \
    "./proxychains.conf" \
    "$HOME/.proxychains/proxychains.conf" \
    "/etc/proxychains4.conf" \
    "/etc/proxychains.conf"; do
    [[ -n "$c" && -f "$c" ]] && { CONF="$c"; break; }
  done
fi
if [[ -z "$SSHTUN_TARGET" ]]; then
  [[ -n "$CONF" && -f "$CONF" ]] || { echo "[!] Brak pliku konfiguracyjnego proxychains" >&2; exit 1; }
  CONF=$(readlink -f "$CONF")
fi

# --- Wspolne funkcje rcfile --------------------------------------------------
read -r -d '' COMMON_RC <<'EOF' || true
[[ -f /etc/bash.bashrc ]] && source /etc/bash.bashrc
[[ -f ~/.bashrc ]] && source ~/.bashrc
[[ -n "${PROXYTERMINAL_RC:-}" ]] && rm -f "$PROXYTERMINAL_RC" 2>/dev/null

__pt_proxies() {
  LD_PRELOAD= awk 'f && !/^[[:space:]]*(#|$)/ {print "      " $0} /^\[ProxyList\]/ {f=1}' "$PROXYCHAINS_CONF_FILE"
}
__pt_mode() {
  LD_PRELOAD= grep -Eo '^[[:space:]]*(strict_chain|dynamic_chain|random_chain|round_robin_chain)' \
    "$PROXYCHAINS_CONF_FILE" | LD_PRELOAD= tr -d '[:space:]' | LD_PRELOAD= head -1
}
__pt_ssh_status() {
  [[ -n "${PT_SSH_TARGET:-}" ]] && echo "Tunel SSH    : ssh -D $PT_SSH_TARGET${PT_SSH_CHAIN:+ (pierwsze ogniwo lancucha)}"
  return 0
}
proxy-ip() {               # publiczne IP widziane przez proxy/tunel
  curl -s --max-time 20 https://ifconfig.me || curl -s --max-time 20 https://api.ipify.org
  echo
}
__pt_set_prompt() {        # $1 = etykieta
  local tag='\[\e[1;35m\]['"$1"']\[\e[0m\]'
  if [[ "$PS1" == *'┌──'* ]]; then
    PS1="${PS1/┌──/┌──${tag}─}"          # prompt Kali (dwuliniowy)
  else
    PS1="${tag} ${PS1:-\u@\h:\w\$ }"
  fi
}
EOF

# ============================================================================
#                             Funkcje pomocnicze
# ============================================================================
find_bin() {   # szuka binarki w PATH oraz typowych katalogach (Go, /usr/local)
  local n="$1" d uhome gp=""
  command -v "$n" 2>/dev/null && return 0
  uhome=$(getent passwd "${SUDO_USER:-$(id -un)}" | cut -d: -f6)
  command -v go >/dev/null 2>&1 && gp=$(go env GOPATH 2>/dev/null || true)
  for d in /usr/local/bin /usr/local/sbin /usr/sbin /sbin /usr/bin \
           "$uhome/go/bin" "$uhome/.local/bin" ${gp:+"$gp/bin"} \
           ${PT_USER_PATH:+${PT_USER_PATH//:/ }}; do
    [[ -x "$d/$n" ]] && { echo "$d/$n"; return 0; }
  done
  return 1
}

free_port() {
  local p
  for _ in $(seq 100); do
    p=$(( 20000 + RANDOM % 40000 ))
    ss -ltnH 2>/dev/null | awk '{print $4}' | grep -q ":$p\$" || { echo "$p"; return 0; }
  done
  return 1
}

__ok()  { printf '  \e[32m[OK]\e[0m    %-20s %s\n' "$1" "$2"; }
__bad() { printf '  \e[31m[BRAK]\e[0m  %-20s %s\n' "$1" "${2:-}"; DEPS_MISSING=1; }

# Zaleznosci wspolne dla trybow z namespace (--strict, --ssh-tun)
check_ns_deps() {
  if IP_BIN=$(find_bin ip);           then __ok ip "$IP_BIN";           else __bad ip; fi
  if SETPRIV_BIN=$(find_bin setpriv); then __ok setpriv "$SETPRIV_BIN"; else __bad setpriv; fi
  if SS_BIN=$(find_bin ss);           then __ok ss "$SS_BIN";           else __bad ss; fi
  if [[ -c /dev/net/tun ]]; then __ok "/dev/net/tun" "jest"; else __bad "/dev/net/tun"; fi
  if [[ $EUID -eq 0 ]] || command -v sudo >/dev/null; then __ok "root/sudo" "jest"; else __bad sudo; fi
}

print_ns_install_hints() {
  [[ -z "${IP_BIN:-}" || -z "${SS_BIN:-}" ]] && echo "  sudo apt install iproute2"
  [[ -z "${SETPRIV_BIN:-}" ]] && echo "  sudo apt install util-linux"
  [[ -c /dev/net/tun ]] || echo "  sudo modprobe tun"
  return 0
}

strict_check_deps() {   # ustawia IP_BIN SETPRIV_BIN SS_BIN MICROSOCKS_BIN TUN_BIN TUN_KIND
  local arch_go arch_hev
  DEPS_MISSING=0
  case "$(uname -m)" in
    x86_64)  arch_go=amd64; arch_hev=x86_64 ;;
    aarch64) arch_go=arm64; arch_hev=arm64 ;;
    armv7l)  arch_go=armv7; arch_hev=arm32hf ;;
    i?86)    arch_go=386;   arch_hev=i686 ;;
    *)       arch_go=$(uname -m); arch_hev=$(uname -m) ;;
  esac
  echo "Zaleznosci trybu --strict:"
  if [[ -n "$LIB" ]]; then __ok libproxychains "$LIB"; else __bad libproxychains; fi
  check_ns_deps
  if MICROSOCKS_BIN=$(find_bin microsocks); then __ok microsocks "$MICROSOCKS_BIN"; else MICROSOCKS_BIN=""; __bad microsocks; fi
  TUN_BIN="" TUN_KIND=""
  if [[ -n "${PT_TUN2SOCKS:-}" && -x "$PT_TUN2SOCKS" ]]; then
    TUN_BIN=$PT_TUN2SOCKS
    [[ "$(basename "$TUN_BIN")" == hev* ]] && TUN_KIND=hev || TUN_KIND=tun2socks
  elif TUN_BIN=$(find_bin tun2socks); then TUN_KIND=tun2socks
  elif TUN_BIN=$(find_bin hev-socks5-tunnel); then TUN_KIND=hev
  else TUN_BIN=""
  fi
  if [[ -n "$TUN_BIN" ]]; then __ok "$TUN_KIND" "$TUN_BIN"; else __bad tun2socks; fi

  [[ $DEPS_MISSING -eq 0 ]] && return 0
  echo; echo -e "\e[1;33mDoinstaluj brakujace elementy (--strict):\e[0m"
  [[ -z "$LIB" ]] && echo "  sudo apt install proxychains4"
  print_ns_install_hints
  [[ -z "$MICROSOCKS_BIN" ]] && echo "  sudo apt install microsocks"
  if [[ -z "$TUN_BIN" ]]; then
    cat <<EOT
  tun2socks (nie ma go w repozytorium Kali), wybierz JEDNA opcje:
    a) z Go:
         go install github.com/xjasonlyu/tun2socks/v2@latest
    b) gotowa binarka tun2socks:
         wget https://github.com/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-${arch_go}.zip
         unzip tun2socks-linux-${arch_go}.zip
         sudo install -m755 tun2socks-linux-${arch_go} /usr/local/bin/tun2socks
    c) alternatywa hev-socks5-tunnel:
         sudo wget -O /usr/local/bin/hev-socks5-tunnel \\
           https://github.com/heiher/hev-socks5-tunnel/releases/latest/download/hev-socks5-tunnel-linux-${arch_hev}
         sudo chmod 755 /usr/local/bin/hev-socks5-tunnel
EOT
  fi
  return 1
}

ssh_check_deps() {      # $1 = nazwa trybu
  DEPS_MISSING=0
  echo "Zaleznosci trybu $1:"
  if SSH_BIN=$(find_bin ssh); then __ok ssh "$SSH_BIN"; else SSH_BIN=""; __bad ssh; fi
  if [[ "$1" == "--ssh-tun" ]]; then
    check_ns_deps
    if PING_BIN=$(find_bin ping); then __ok ping "$PING_BIN"
    else printf '  \e[33m[--]\e[0m    %-20s %s\n' ping "brak (opcjonalny, do testu tunelu): sudo apt install iputils-ping"; fi
  fi
  [[ $DEPS_MISSING -eq 0 ]] && return 0
  echo; echo -e "\e[1;33mDoinstaluj brakujace elementy ($1):\e[0m"
  [[ -z "$SSH_BIN" ]] && echo "  sudo apt install openssh-client"
  [[ "$1" == "--ssh-tun" ]] && print_ns_install_hints
  return 1
}

# Uruchamia interaktywna powloke uzytkownika wewnatrz namespace ($1), rcfile ($2),
# reszta argumentow = dodatkowe zmienne srodowiskowe
ns_user_shell() {
  local ns="$1" rc="$2"; shift 2
  local U="${SUDO_USER:-root}"
  trap '' INT
  set +e
  "$IP_BIN" netns exec "$ns" "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
    env -u LD_PRELOAD -u SUDO_COMMAND -u SUDO_USER -u SUDO_UID -u SUDO_GID \
      HOME="$(getent passwd "$U" | cut -d: -f6)" USER="$U" LOGNAME="$U" \
      PATH="${PT_USER_PATH:-$PATH}" PROXYTERMINAL_RC="" "$@" \
      bash --rcfile "$rc" -i
  set -e
  trap 'exit 130' INT
}

# ============================================================================
#                 --ssh : tunel `ssh -D` jako proxy SOCKS5
# ============================================================================
SSH_CTL="" SSH_CONF=""
ssh_socks_stop() {
  unset LD_PRELOAD
  [[ -n "$SSH_CTL" ]] && env -u LD_PRELOAD ssh -S "$SSH_CTL" -O exit "$SSH_TARGET" >/dev/null 2>&1
  rm -f "$SSH_CONF" "$SSH_CTL"
  [[ -n "$SSH_CTL" ]] && echo "[proxyterminal] tunel SSH do $SSH_TARGET zamkniety."
  SSH_CTL=""
}

ssh_socks_start() {
  ssh_check_deps --ssh >/dev/null || { ssh_check_deps --ssh; exit 1; }
  local port
  port=$(free_port) || { echo "[!] Brak wolnego portu" >&2; exit 1; }
  SSH_CTL=$(mktemp -u "${TMPDIR:-/tmp}/pt-ssh.XXXXXX")
  trap ssh_socks_stop EXIT
  trap 'exit 130' INT TERM HUP
  echo "[*] Zestawiam tunel SSH do $SSH_TARGET (SOCKS5 127.0.0.1:$port)"
  # -f: przejdz w tlo dopiero PO uwierzytelnieniu (dziala pytanie o haslo / klucz)
  env -u LD_PRELOAD ssh -f -N -M -S "$SSH_CTL" -D "127.0.0.1:$port" \
      -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$SSH_TARGET" \
    || { SSH_CTL=""; echo "[!] Nie udalo sie zestawic tunelu SSH" >&2; exit 1; }

  SSH_CONF=$(mktemp "${TMPDIR:-/tmp}/proxyterminal-ssh.XXXXXX.conf"); chmod 644 "$SSH_CONF"
  if [[ $SSH_CHAIN -eq 1 ]]; then
    # wstaw tunel SSH jako pierwsze ogniwo lancucha z oryginalnego pliku
    awk -v p="$port" '{print} /^\[ProxyList\]/ {print "socks5 127.0.0.1 " p}' "$CONF" >"$SSH_CONF"
    if ! grep -Eq '^[[:space:]]*strict_chain' "$CONF"; then
      echo "[!] UWAGA: --ssh-chain dziala przewidywalnie tylko ze strict_chain w $CONF" >&2
    fi
  else
    cat >"$SSH_CONF" <<EOC
# wygenerowane przez proxyterminal dla: ssh -D $SSH_TARGET
strict_chain
proxy_dns
remote_dns_subnet 224
tcp_read_time_out 15000
tcp_connect_time_out 8000
[ProxyList]
socks5 127.0.0.1 $port
EOC
  fi
  CONF="$SSH_CONF"
  export PT_SSH_TARGET="$SSH_TARGET"
  [[ $SSH_CHAIN -eq 1 ]] && export PT_SSH_CHAIN=1
  return 0
}

# ============================================================================
#            --strict : namespace + tun2socks + microsocks/proxychains
# ============================================================================
strict_run() {   # dziala jako root
  local U="${SUDO_USER:-root}"
  local NS="pt$$" VH="pt$$h" VN="pt$$n" TUN="ptun0" PORT=1080
  local DNS="${PT_DNS:-1.1.1.1}" o n
  for n in $(seq 0 253); do
    o=$(( ($$ + n) % 254 + 1 ))
    "$IP_BIN" -4 addr show | grep -q "10\.231\.$o\." || break
  done
  local HOSTIP="10.231.$o.1" NSIP="10.231.$o.2"
  WORK=$(mktemp -d /tmp/proxyterminal-strict.XXXXXX); chmod 755 "$WORK"
  MS_PID="" TUN_PID=""
  # losowe dane logowania do microsocks - zeby nikt inny (inni uzytkownicy, siec LAN)
  # nie mogl korzystac z tego lokalnego SOCKS-a i Twojego lancucha proxy
  local SOCKS_USER SOCKS_PASS
  SOCKS_USER="pt$(head -c6 /dev/urandom | od -An -tx1 | tr -d ' \n')"
  SOCKS_PASS="$(head -c24 /dev/urandom | od -An -tx1 | tr -d ' \n')"

  strict_cleanup() {
    set +e
    trap - EXIT INT TERM HUP
    local p
    for p in $("$IP_BIN" netns pids "$NS" 2>/dev/null); do kill "$p" 2>/dev/null; done
    [[ -n "$MS_PID" ]] && kill "$MS_PID" 2>/dev/null
    sleep 0.3
    for p in $("$IP_BIN" netns pids "$NS" 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
    "$IP_BIN" netns del "$NS" 2>/dev/null
    "$IP_BIN" link del "$VH" 2>/dev/null
    rm -rf "/etc/netns/$NS" "$WORK"
    echo "[proxyterminal] namespace $NS usuniety."
  }
  trap strict_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  echo "[*] Tworze network namespace $NS ($HOSTIP <-> $NSIP)"
  "$IP_BIN" netns add "$NS"
  "$IP_BIN" link add "$VH" type veth peer name "$VN"
  "$IP_BIN" link set "$VN" netns "$NS"
  "$IP_BIN" addr add "$HOSTIP/30" dev "$VH"
  "$IP_BIN" link set "$VH" up
  "$IP_BIN" -n "$NS" addr add "$NSIP/30" dev "$VN"
  "$IP_BIN" -n "$NS" link set "$VN" up
  "$IP_BIN" -n "$NS" link set lo up
  "$IP_BIN" netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true

  # DNS: zapytania po TCP (options use-vc) -> tun -> proxy
  mkdir -p "/etc/netns/$NS"
  printf 'nameserver %s\noptions use-vc\n' "$DNS" >"/etc/netns/$NS/resolv.conf"

  echo "[*] Uruchamiam microsocks pod proxychains ($CONF)"
  : >"$WORK/proxychains.log"; chmod 644 "$WORK/proxychains.log"
  "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
    env LD_PRELOAD="$LIB" PROXYCHAINS_CONF_FILE="$CONF" \
    "$MICROSOCKS_BIN" -i "$HOSTIP" -p "$PORT" -u "$SOCKS_USER" -P "$SOCKS_PASS" \
    >>"$WORK/proxychains.log" 2>&1 &
  MS_PID=$!
  for n in $(seq 50); do
    "$SS_BIN" -ltn | grep -q "$HOSTIP:$PORT" && break
    kill -0 "$MS_PID" 2>/dev/null || { cat "$WORK/proxychains.log"; echo "[!] microsocks nie wystartowal" >&2; exit 1; }
    sleep 0.1
  done

  echo "[*] Uruchamiam $TUN_KIND w namespace"
  : >"$WORK/tun.log"; chmod 600 "$WORK/tun.log"
  if [[ "$TUN_KIND" == hev ]]; then
    ( umask 077; : >"$WORK/hev.yml" )      # plik z haslem tylko dla roota
    cat >"$WORK/hev.yml" <<EOY
tunnel:
  name: $TUN
  mtu: 8500
  ipv4: 198.18.0.1
socks5:
  port: $PORT
  address: $HOSTIP
  username: '$SOCKS_USER'
  password: '$SOCKS_PASS'
  udp: 'udp'
misc:
  log-level: warn
EOY
    "$IP_BIN" netns exec "$NS" "$TUN_BIN" "$WORK/hev.yml" >>"$WORK/tun.log" 2>&1 &
  else
    # konfiguracja w pliku (tylko root), a nie w argumentach - haslo nie jest widoczne w `ps`
    ( umask 077; cat >"$WORK/tun2socks.yml" <<EOY
device: tun://$TUN
proxy: socks5://$SOCKS_USER:$SOCKS_PASS@$HOSTIP:$PORT
loglevel: warning
EOY
    )
    "$IP_BIN" netns exec "$NS" "$TUN_BIN" --config "$WORK/tun2socks.yml" >>"$WORK/tun.log" 2>&1 &
  fi
  TUN_PID=$!
  for n in $(seq 50); do
    "$IP_BIN" -n "$NS" link show "$TUN" >/dev/null 2>&1 && break
    kill -0 "$TUN_PID" 2>/dev/null || { cat "$WORK/tun.log"; echo "[!] $TUN_KIND nie wystartowal" >&2; exit 1; }
    sleep 0.1
  done
  "$IP_BIN" -n "$NS" addr add 198.18.0.1/15 dev "$TUN" 2>/dev/null || true
  "$IP_BIN" -n "$NS" link set "$TUN" up
  "$IP_BIN" -n "$NS" route replace default dev "$TUN"

  local RC="$WORK/rc"
  { printf '%s\n' "$COMMON_RC"; cat <<'EOF'; } >"$RC"
unset LD_PRELOAD    # niepotrzebne: caly ruch i tak idzie przez tun -> proxy
proxy-status() {
  echo "Tryb         : STRICT (namespace $PT_NS, $PT_TUN_KIND -> microsocks -> proxychains)"
  __pt_ssh_status
  echo "Konfiguracja : $PROXYCHAINS_CONF_FILE"
  echo "Tryb lancucha: $(__pt_mode)"
  echo "DNS          : $PT_DNS (TCP, przez proxy)"
  echo "Proxy:"; __pt_proxies
}
proxy-log() { tail -n 50 -f "$PT_WORK/proxychains.log"; }
proxy-help() {
  cat <<'H'
  proxy-status    - konfiguracja i lista proxy
  proxy-ip        - zewnetrzne IP (przez proxy)
  proxy-log       - podglad logu proxychains (polaczenia lancucha)
  exit            - wyjdz (namespace zostanie usuniety)
H
}
__pt_set_prompt "PROXY-STRICT${PT_SSH_TARGET:+:ssh}:$(__pt_mode)"
printf '\e[1;35m=== proxyterminal --strict ===\e[0m  ruch TCP KAZDEGO programu (tez Go) przez proxychains\n'
proxy-status
cat <<'N'
Ograniczenia:
  * UDP (QUIC, nmap -sU) i ICMP (ping, traceroute) nie dzialaja - SOCKS/microsocks nie przenosi UDP
  * nmap -sS/-O (surowe pakiety) daje bledne wyniki -> uzywaj: nmap -sT -Pn -n ...
  * sudo w tym terminalu tez dziala przez proxy (namespace obejmuje roota)
Wpisz proxy-help aby zobaczyc komendy pomocnicze.
N
EOF
  chmod 644 "$RC"

  echo "[*] Gotowe. Uruchamiam powloke jako $U"
  ns_user_shell "$NS" "$RC" PROXYTERMINAL=strict PROXYCHAINS_CONF_FILE="$CONF" \
    PT_NS="$NS" PT_WORK="$WORK" PT_TUN_KIND="$TUN_KIND" PT_DNS="$DNS" \
    PT_SSH_TARGET="${PT_SSH_TARGET:-}" PT_SSH_CHAIN="${PT_SSH_CHAIN:-}"
}

# ============================================================================
#            --ssh-tun : VPN warstwy 3 przez `ssh -w` w namespace
# ============================================================================
sshtun_remote_help() {   # $1 = numer tun na serwerze, $2 = adres serwera w tunelu, $3 = adres lokalny
  cat <<EOT
  ----------------------------------------------------------------------------
  Po stronie SERWERA (jako root) musi byc skonfigurowane:
    1) /etc/ssh/sshd_config:   PermitTunnel point-to-point
       (logowanie jako root: PermitRootLogin prohibit-password)  ->  systemctl restart ssh
       Jesli logujesz sie jako zwykly uzytkownik, utworz wczesniej urzadzenie:
         ip tuntap add dev tun$1 mode tun user <UZYTKOWNIK>
    2) Po zestawieniu tunelu (pojawia sie tun$1 na serwerze):
         ip addr add $2 peer $3 dev tun$1
         ip link set tun$1 up
         sysctl -w net.ipv4.ip_forward=1
         iptables -t nat -A POSTROUTING -s $3/32 -o <INTERFEJS_WYJSCIOWY> -j MASQUERADE
       (INTERFEJS_WYJSCIOWY: ip route get 1.1.1.1 | grep -o 'dev [^ ]*')
  Szczegoly i konfiguracja automatyczna/trwala: SSH-TUN.md
  ----------------------------------------------------------------------------
EOT
}

sshtun_run() {   # dziala jako root
  local U="${SUDO_USER:-root}" UH
  UH=$(getent passwd "$U" | cut -d: -f6)
  local NS="pt$$" LN n
  local LOCAL_IP="${PT_TUN_LOCAL:-10.99.0.2}" PEER_IP="${PT_TUN_PEER:-10.99.0.1}"
  local DNS="${PT_DNS:-1.1.1.1}" RN="$SSHTUN_REMOTE"
  for n in $(seq 10 99); do
    "$IP_BIN" link show "tun$n" >/dev/null 2>&1 || { LN=$n; break; }
  done
  [[ -n "${LN:-}" ]] || { echo "[!] Brak wolnego numeru tun" >&2; exit 1; }
  WORK=$(mktemp -d /tmp/proxyterminal-sshtun.XXXXXX)
  chown "$U" "$WORK"; chmod 755 "$WORK"
  local CTL="$WORK/ssh.ctl"

  sshtun_cleanup() {
    set +e
    trap - EXIT INT TERM HUP
    local p
    [[ -S "$CTL" ]] && "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
        env HOME="$UH" ssh -S "$CTL" -O exit "$SSHTUN_TARGET" >/dev/null 2>&1
    for p in $("$IP_BIN" netns pids "$NS" 2>/dev/null); do kill "$p" 2>/dev/null; done
    sleep 0.3
    for p in $("$IP_BIN" netns pids "$NS" 2>/dev/null); do kill -9 "$p" 2>/dev/null; done
    "$IP_BIN" netns exec "$NS" "$IP_BIN" tuntap del dev "tun$LN" mode tun 2>/dev/null
    "$IP_BIN" netns del "$NS" 2>/dev/null
    "$IP_BIN" tuntap del dev "tun$LN" mode tun 2>/dev/null
    rm -rf "/etc/netns/$NS" "$WORK"
    echo "[proxyterminal] tunel ssh -w i namespace $NS usuniete."
  }
  trap sshtun_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  echo "[*] Tworze namespace $NS i urzadzenie tun$LN (wlasciciel: $U)"
  "$IP_BIN" netns add "$NS"
  "$IP_BIN" -n "$NS" link set lo up
  "$IP_BIN" netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true
  "$IP_BIN" tuntap add dev "tun$LN" mode tun user "$U"
  mkdir -p "/etc/netns/$NS"
  printf 'nameserver %s\n' "$DNS" >"/etc/netns/$NS/resolv.conf"

  echo "[*] Laczenie: ssh -w $LN:$RN $SSHTUN_TARGET"
  sshtun_remote_help "$RN" "$PEER_IP" "$LOCAL_IP"
  # ssh dziala jako uzytkownik (jego klucze/agent), w GLOWNYM namespace -
  # jego wlasne polaczenie TCP do serwera idzie normalna siecia
  "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
    env HOME="$UH" USER="$U" LOGNAME="$U" ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$SSH_AUTH_SOCK"} \
    ssh -f -N -M -S "$CTL" -w "$LN:$RN" -o Tunnel=point-to-point \
        -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
        "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$SSHTUN_TARGET" \
    || { echo "[!] ssh -w nie powiodlo sie (PermitTunnel? uprawnienia do tun$RN na serwerze?)" >&2; exit 1; }

  # poczekaj az ssh faktycznie otworzy lokalny tun$LN (fdinfo: "iff: tun$LN")
  local attached=0
  for n in $(seq 100); do
    if grep -qs "^iff:[[:space:]]*tun$LN\$" /proc/[0-9]*/fdinfo/* 2>/dev/null; then attached=1; break; fi
    sleep 0.1
  done
  [[ $attached -eq 1 ]] || { echo "[!] ssh nie podlaczyl sie do tun$LN (serwer odrzucil tunel?)" >&2; exit 1; }

  # przenies podlaczony tun do namespace i ustaw routing
  "$IP_BIN" link set "tun$LN" netns "$NS"
  "$IP_BIN" -n "$NS" addr add "$LOCAL_IP" peer "$PEER_IP" dev "tun$LN"
  "$IP_BIN" -n "$NS" link set "tun$LN" up
  "$IP_BIN" -n "$NS" route replace default via "$PEER_IP" dev "tun$LN"

  echo "[*] Sprawdzam druga strone tunelu ($PEER_IP)..."
  local ok_peer=0 ok_net=0
  for n in 1 2 3 4 5 6 7 8 9 10; do
    if "$IP_BIN" netns exec "$NS" ping -c1 -W1 "$PEER_IP" >/dev/null 2>&1; then ok_peer=1; break; fi
  done
  if [[ $ok_peer -eq 1 ]]; then
    echo -e "  \e[32m[OK]\e[0m serwer odpowiada w tunelu"
    "$IP_BIN" netns exec "$NS" ping -c1 -W3 1.1.1.1 >/dev/null 2>&1 && ok_net=1
    if [[ $ok_net -eq 1 ]]; then echo -e "  \e[32m[OK]\e[0m internet przez serwer dziala"
    else echo -e "  \e[33m[!]\e[0m brak internetu przez serwer - sprawdz ip_forward i MASQUERADE (krok 2)"; fi
  else
    echo -e "  \e[33m[!]\e[0m $PEER_IP nie odpowiada - skonfiguruj serwer wg instrukcji powyzej."
    echo "      Terminal i tak sie otworzy; ruch zacznie dzialac, gdy serwer bedzie gotowy."
  fi

  local RC="$WORK/rc"
  { printf '%s\n' "$COMMON_RC"; cat <<'EOF'; } >"$RC"
unset LD_PRELOAD
proxy-status() {
  echo "Tryb         : SSH-TUN (ssh -w, VPN warstwy 3, namespace $PT_NS)"
  echo "Serwer       : $PT_SSHTUN_TARGET (tun$PT_TUN_REMOTE_N)"
  echo "Adresy       : lokalny $PT_TUN_LOCAL  <->  serwer $PT_TUN_PEER (lokalnie tun$PT_TUN_LN)"
  echo "DNS          : $PT_DNS"
  ip route
}
proxy-check() { ping -c1 -W2 "$PT_TUN_PEER" && ping -c1 -W3 1.1.1.1; }
proxy-help() {
  cat <<'H'
  proxy-status    - parametry tunelu i tablica routingu
  proxy-check     - ping serwera w tunelu i internetu przez niego
  proxy-ip        - zewnetrzne IP (powinno byc IP serwera)
  exit            - wyjdz (tunel i namespace zostana usuniete)
H
}
__pt_set_prompt "SSH-TUN:$PT_SSHTUN_TARGET"
printf '\e[1;35m=== proxyterminal --ssh-tun ===\e[0m  caly ruch IP (TCP/UDP/ICMP) przez ssh -w\n'
proxy-status
echo "Wpisz proxy-help aby zobaczyc komendy pomocnicze."
EOF
  chmod 644 "$RC"

  echo "[*] Gotowe. Uruchamiam powloke jako $U"
  ns_user_shell "$NS" "$RC" PROXYTERMINAL=ssh-tun PT_NS="$NS" PT_SSHTUN_TARGET="$SSHTUN_TARGET" \
    PT_TUN_REMOTE_N="$RN" PT_TUN_LN="$LN" PT_TUN_LOCAL="$LOCAL_IP" PT_TUN_PEER="$PEER_IP" PT_DNS="$DNS"
}

# ============================================================================
#                                Dispatcher
# ============================================================================
if [[ $CHECK_ONLY -eq 1 ]]; then
  rc=0
  strict_check_deps || rc=1; echo
  ssh_check_deps --ssh-tun || rc=1; echo
  [[ $rc -eq 0 ]] && echo "Wszystkie zaleznosci sa dostepne." || echo "Brakuje niektorych zaleznosci (patrz wyzej)."
  exit $rc
fi

if [[ -n "${PROXYTERMINAL:-}" && $STRICT_ROOT -eq 0 && $SSHTUN_ROOT -eq 0 ]]; then
  echo "[!] Juz jestes w proxyterminal ($PROXYTERMINAL) - wyjdz z niego najpierw." >&2; exit 1
fi

# --- --ssh-tun ---------------------------------------------------------------
if [[ -n "$SSHTUN_TARGET" ]]; then
  ssh_check_deps --ssh-tun >/dev/null || { ssh_check_deps --ssh-tun; exit 1; }
  if [[ $SSHTUN_ROOT -eq 0 && $EUID -ne 0 ]]; then
    echo "[*] Tryb --ssh-tun wymaga roota (namespace, tun) - uruchamiam przez sudo"
    exec sudo env PT_USER_PATH="$PATH" PT_DNS="${PT_DNS:-}" TERM="${TERM:-xterm}" \
      PT_SSH_OPTS="$SSH_OPTS_STR" PT_TUN_LOCAL="${PT_TUN_LOCAL:-}" PT_TUN_PEER="${PT_TUN_PEER:-}" \
      ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$SSH_AUTH_SOCK"} \
      "$SELF" --ssh-tun-root "$SSHTUN_TARGET" --ssh-tun-remote "$SSHTUN_REMOTE"
  fi
  for v in PT_DNS PT_TUN_LOCAL PT_TUN_PEER; do [[ -n "${!v:-}" ]] || unset "$v"; done
  PT_USER_PATH="${PT_USER_PATH:-$PATH}"
  sshtun_run
  exit 0
fi

# --- --ssh (dziala z trybem domyslnym i --strict) ----------------------------
if [[ -n "$SSH_TARGET" && $STRICT_ROOT -eq 0 ]]; then
  if [[ $STRICT -eq 1 ]]; then
    # sprawdz --strict PRZED zestawieniem tunelu
    strict_check_deps >/dev/null || { strict_check_deps; echo; echo "[!] Tryb --strict niedostepny." >&2; exit 1; }
  fi
  ssh_socks_start
fi

# --- --strict ----------------------------------------------------------------
if [[ $STRICT -eq 1 ]]; then
  if [[ $STRICT_ROOT -eq 0 ]]; then
    strict_check_deps >/dev/null || { strict_check_deps; echo; echo "[!] Tryb --strict niedostepny - doinstaluj powyzsze." >&2; exit 1; }
    if [[ $EUID -ne 0 ]]; then
      echo "[*] Tryb --strict wymaga roota (namespace, tun) - uruchamiam przez sudo"
      # bez exec: po wyjsciu trzeba jeszcze zamknac ewentualny tunel SSH
      sudo env PT_USER_PATH="$PATH" PT_TUN2SOCKS="$TUN_BIN" PT_DNS="${PT_DNS:-}" \
        TERM="${TERM:-xterm}" PT_SSH_TARGET="${PT_SSH_TARGET:-}" PT_SSH_CHAIN="${PT_SSH_CHAIN:-}" \
        "$SELF" --strict-root -f "$CONF" || true
      exit 0
    fi
    PT_USER_PATH="${PT_USER_PATH:-$PATH}"
  else
    [[ $EUID -eq 0 ]] || { echo "[!] --strict-root wymaga roota" >&2; exit 1; }
    [[ -n "${PT_DNS:-}" ]] || unset PT_DNS
    strict_check_deps >/dev/null || { strict_check_deps; exit 1; }
  fi
  strict_run
  exit 0
fi

# ============================================================================
#                      TRYB DOMYSLNY (LD_PRELOAD)
# ============================================================================
export PROXYCHAINS_CONF_FILE="$CONF"
export PROXYTERMINAL_LIB="$LIB"
export PROXYTERMINAL=1
[[ $QUIET -eq 1 ]] && export PROXYCHAINS_QUIET_MODE=1

if [[ -n "$CMD" ]]; then
  export LD_PRELOAD="$LIB${LD_PRELOAD:+:$LD_PRELOAD}"
  if [[ -n "$SSH_TARGET" ]]; then bash -c "$CMD"; exit $?; fi
  exec bash -c "$CMD"
fi

RC=$(mktemp "${TMPDIR:-/tmp}/proxyterminal.XXXXXX.rc")
{ printf '%s\n' "$COMMON_RC"; cat <<'EOF'; } >"$RC"
# ponownie wymus LD_PRELOAD (gdyby .bashrc go zmienil)
case ":${LD_PRELOAD:-}:" in
  *":$PROXYTERMINAL_LIB:"*) ;;
  *) export LD_PRELOAD="$PROXYTERMINAL_LIB${LD_PRELOAD:+:$LD_PRELOAD}" ;;
esac

# --- ostrzezenie dla binarek, ktorych LD_PRELOAD NIE obejmie ------------------
declare -A __PT_CACHE=()
__pt_is_static() {          # 0 = statyczna (np. Go) -> ruch NIE pojdzie przez proxy
  local p="$1"
  [[ -n "${__PT_CACHE[$p]+x}" ]] && return "${__PT_CACHE[$p]}"
  local r=1
  if [[ -f "$p" ]] && LD_PRELOAD= head -c4 "$p" 2>/dev/null | LD_PRELOAD= grep -q $'\x7fELF'; then
    if ! LD_PRELOAD= LC_ALL=C readelf -l "$p" 2>/dev/null | LD_PRELOAD= grep -q 'INTERP'; then r=0; fi
  fi
  __PT_CACHE[$p]=$r
  return $r
}
__pt_preexec() {
  [[ -n "${COMP_LINE:-}" || "$BASH_COMMAND" == __pt_* ]] && return
  local w=( $BASH_COMMAND ) cmd i=0
  while (( i < ${#w[@]} )); do          # pomin sudo/env/VAR=... /opcje
    case "${w[i]}" in
      sudo|env|exec|time|nohup|*=*|-*) ((i++)) ;;
      *) break ;;
    esac
  done
  cmd="${w[i]:-}"
  [[ -z "$cmd" ]] && return
  [[ "$(type -t "$cmd" 2>/dev/null)" == "file" ]] || return
  local path; path=$(type -P "$cmd")
  if __pt_is_static "$path"; then
    printf '\e[1;31m[proxyterminal] UWAGA: %s jest statycznie linkowany (np. Go) -> jego ruch OMINIE proxy!\e[0m\n' "$cmd" >&2
    printf '\e[1;31m                Uzyj jego opcji proxy (np. -proxy socks5://...) albo trybu --strict.\e[0m\n' >&2
  fi
  if [[ "${w[0]}" == "sudo" ]]; then
    printf '\e[33m[proxyterminal] sudo czysci LD_PRELOAD -> uzyj: proxy-sudo %s ...\e[0m\n' "$cmd" >&2
  fi
}
trap '__pt_preexec' DEBUG

proxy-status() {
  __pt_ssh_status
  echo "Konfiguracja : $PROXYCHAINS_CONF_FILE"
  echo "Biblioteka   : $PROXYTERMINAL_LIB"
  echo "Tryb lancucha: $(__pt_mode)"
  echo "Proxy:"; __pt_proxies
}
noproxy() {                # uruchom pojedyncza komende BEZ proxy
  env -u LD_PRELOAD -u PROXYCHAINS_CONF_FILE "$@"
}
proxy-sudo() {             # sudo z zachowaniem proxy
  sudo env LD_PRELOAD="$LD_PRELOAD" PROXYCHAINS_CONF_FILE="$PROXYCHAINS_CONF_FILE" \
    ${PROXYCHAINS_QUIET_MODE:+PROXYCHAINS_QUIET_MODE=1} "$@"
}
proxy-help() {
  cat <<'H'
  proxy-status    - pokaz konfiguracje i liste proxy
  proxy-ip        - sprawdz zewnetrzne IP (przez proxy)
  proxy-sudo CMD  - uruchom CMD jako root z zachowaniem proxy
  noproxy CMD     - uruchom CMD z pominieciem proxy
  exit            - wyjdz z terminala proxy
H
}

__pt_set_prompt "PROXY${PT_SSH_TARGET:+:ssh}:$(__pt_mode)"
printf '\e[1;35m=== proxyterminal ===\e[0m  caly ruch TCP + DNS przez proxychains\n'
proxy-status
cat <<'N'
Ograniczenia (wlasciwosci proxychains, nie tego skryptu):
  * tylko TCP; UDP/ICMP (ping, traceroute, nmap -sS/-sU/-O) NIE ida przez proxy
    -> dla nmap uzywaj: nmap -sT -Pn -n ...
  * binarki statyczne (wiele narzedzi Go: nuclei, httpx, subfinder, ffuf...)
    ignoruja LD_PRELOAD -> zostaniesz ostrzezony; pelne pokrycie: --strict
Wpisz proxy-help aby zobaczyc komendy pomocnicze.
N
EOF

export PROXYTERMINAL_RC="$RC"
export LD_PRELOAD="$LIB${LD_PRELOAD:+:$LD_PRELOAD}"
if [[ -n "$SSH_TARGET" ]]; then
  bash --rcfile "$RC" -i || true      # bez exec: po wyjsciu zamykamy tunel SSH
  exit 0
fi
exec bash --rcfile "$RC" -i
