#!/usr/bin/env bash
# proxyterminal - interactive bash shell in which EVERY command you run
# sends its network traffic through a proxy (proxychains4 / SSH tunnel).
#
# Usage:
#   proxyterminal.sh [-f file.conf] [-q] [-c "command"] [--strict] [--ssh TARGET [--ssh-chain] [--ssh-port N]]
#   proxyterminal.sh --ssh-tun TARGET [--ssh-port N] [--ssh-tun-remote N]
#   proxyterminal.sh --check-deps
#
#   -f              proxychains config file (default lookup same as proxychains4:
#                   $PROXYCHAINS_CONF_FILE, ./proxychains.conf, ~/.proxychains/proxychains.conf,
#                   /etc/proxychains4.conf, /etc/proxychains.conf)
#   -q              quiet proxychains output
#   -c CMD          run a single command and exit (default mode)
#   --strict        namespace + tun2socks: TCP from EVERY program (incl. Go) via proxy (sudo)
#   --ssh TARGET    `ssh -D` tunnel (SOCKS5) as the proxy; TARGET = user@host (works with --strict)
#   --ssh-chain     with --ssh: SSH tunnel as the FIRST hop before the chain from the .conf file
#   --ssh-port N    SSH server port for --ssh / --ssh-tun (default: 22 or ~/.ssh/config)
#   --ssh-opts STR  extra ssh options, e.g. "-i ~/.ssh/key -o ConnectTimeout=10"
#   --ssh-tun TARGET  layer-3 VPN via `ssh -w` in a separate namespace: TCP+UDP+ICMP (sudo;
#                   server side needs root/PermitTunnel - see SSH-TUN.md)
#   --ssh-tun-remote N  tunN device number on the server (default 0)
#   --check-deps    check dependencies of the --strict and --ssh-tun modes
#
# Variables: PT_DNS (DNS inside the namespace, default 1.1.1.1), PT_TUN2SOCKS (tun2socks path),
#            PT_TUN_LOCAL / PT_TUN_PEER (--ssh-tun addresses, default 10.99.0.2 / 10.99.0.1)
set -euo pipefail

SELF=$(readlink -f "${BASH_SOURCE[0]}")
CONF="" QUIET=0 CMD="" SSH_PORT=""
STRICT=0 STRICT_ROOT=0 CHECK_ONLY=0
SSH_TARGET="" SSH_CHAIN=0 SSH_OPTS_STR="${PT_SSH_OPTS:-}"
SSHTUN_TARGET="" SSHTUN_ROOT=0 SSHTUN_REMOTE="${PT_TUN_REMOTE_N:-0}"

# --- 0. Arguments ------------------------------------------------------------
ARGS=()
while (( $# )); do
  case "$1" in
    --strict)          STRICT=1 ;;
    --strict-root)     STRICT=1; STRICT_ROOT=1 ;;          # internal (after sudo)
    --check-deps)      CHECK_ONLY=1 ;;
    --ssh)             SSH_TARGET="${2:?--ssh requires a user@host target}"; shift ;;
    --ssh-chain)       SSH_CHAIN=1 ;;
    --ssh-opts)        SSH_OPTS_STR="${2:?--ssh-opts requires a value}"; shift ;;
    --ssh-port)        SSH_PORT="${2:?--ssh-port requires a port number}"; shift ;;
    --ssh-tun)         SSHTUN_TARGET="${2:?--ssh-tun requires a user@host target}"; shift ;;
    --ssh-tun-root)    SSHTUN_TARGET="${2:?}"; SSHTUN_ROOT=1; shift ;;   # internal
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
    h) sed -n '2,26p' "$SELF" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown option. Use -h." >&2; exit 1 ;;
  esac
done
if [[ -n "$SSH_PORT" ]]; then
  if ! [[ "$SSH_PORT" =~ ^[0-9]+$ ]] || (( SSH_PORT < 1 || SSH_PORT > 65535 )); then
    echo "[!] --ssh-port must be a number between 1 and 65535" >&2; exit 1
  fi
  if [[ -z "$SSH_TARGET" && -z "$SSHTUN_TARGET" ]]; then
    echo "[!] --ssh-port requires --ssh or --ssh-tun" >&2; exit 1
  fi
  # prepended to the ssh options (also carried through the sudo re-exec via PT_SSH_OPTS)
  SSH_OPTS_STR="-p $SSH_PORT${SSH_OPTS_STR:+ $SSH_OPTS_STR}"
fi
read -r -a SSH_OPTS <<<"$SSH_OPTS_STR" || true

if [[ -n "$SSHTUN_TARGET" && ( $STRICT -eq 1 || -n "$SSH_TARGET" ) ]]; then
  echo "[!] --ssh-tun cannot be combined with --strict or --ssh (it is a separate VPN mode)." >&2; exit 1
fi
[[ $SSH_CHAIN -eq 1 && -z "$SSH_TARGET" ]] && { echo "[!] --ssh-chain requires --ssh" >&2; exit 1; }
[[ "$SSHTUN_REMOTE" =~ ^[0-9]+$ ]] || { echo "[!] --ssh-tun-remote must be a number" >&2; exit 1; }

# --- 1. libproxychains library ---------------------------------------------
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
  echo "[!] libproxychains not found. Install it: sudo apt install proxychains4" >&2
  exit 1
fi

# --- 2. Config file (same lookup order as proxychains4) -----------------------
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
  [[ -n "$CONF" && -f "$CONF" ]] || { echo "[!] No proxychains config file found" >&2; exit 1; }
  CONF=$(readlink -f "$CONF")
fi

# --- Shared rcfile functions --------------------------------------------------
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
  [[ -n "${PT_SSH_TARGET:-}" ]] && echo "SSH tunnel   : ssh -D $PT_SSH_TARGET${PT_SSH_CHAIN:+ (first hop of the chain)}"
  return 0
}
proxy-ip() {               # public IP as seen through the proxy/tunnel
  curl -s --max-time 20 https://ifconfig.me || curl -s --max-time 20 https://api.ipify.org
  echo
}
__pt_set_prompt() {        # $1 = label
  local tag='\[\e[1;35m\]['"$1"']\[\e[0m\]'
  if [[ "$PS1" == *'┌──'* ]]; then
    PS1="${PS1/┌──/┌──${tag}─}"          # Kali prompt (two-line)
  else
    PS1="${tag} ${PS1:-\u@\h:\w\$ }"
  fi
}
EOF

# ============================================================================
#                             Helper functions
# ============================================================================
find_bin() {   # find a binary in PATH and common dirs (Go, /usr/local)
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

__ok()  { printf '  \e[32m[OK]\e[0m       %-20s %s\n' "$1" "$2"; }
__bad() { printf '  \e[31m[MISSING]\e[0m  %-20s %s\n' "$1" "${2:-}"; DEPS_MISSING=1; }

# Dependencies shared by the namespace modes (--strict, --ssh-tun)
check_ns_deps() {
  if IP_BIN=$(find_bin ip);           then __ok ip "$IP_BIN";           else __bad ip; fi
  if SETPRIV_BIN=$(find_bin setpriv); then __ok setpriv "$SETPRIV_BIN"; else __bad setpriv; fi
  if SS_BIN=$(find_bin ss);           then __ok ss "$SS_BIN";           else __bad ss; fi
  if [[ -c /dev/net/tun ]]; then __ok "/dev/net/tun" "present"; else __bad "/dev/net/tun"; fi
  if [[ $EUID -eq 0 ]] || command -v sudo >/dev/null; then __ok "root/sudo" "present"; else __bad sudo; fi
}

print_ns_install_hints() {
  [[ -z "${IP_BIN:-}" || -z "${SS_BIN:-}" ]] && echo "  sudo apt install iproute2"
  [[ -z "${SETPRIV_BIN:-}" ]] && echo "  sudo apt install util-linux"
  [[ -c /dev/net/tun ]] || echo "  sudo modprobe tun"
  return 0
}

strict_check_deps() {   # sets IP_BIN SETPRIV_BIN SS_BIN MICROSOCKS_BIN TUN_BIN TUN_KIND
  local arch_go arch_hev
  DEPS_MISSING=0
  case "$(uname -m)" in
    x86_64)  arch_go=amd64; arch_hev=x86_64 ;;
    aarch64) arch_go=arm64; arch_hev=arm64 ;;
    armv7l)  arch_go=armv7; arch_hev=arm32hf ;;
    i?86)    arch_go=386;   arch_hev=i686 ;;
    *)       arch_go=$(uname -m); arch_hev=$(uname -m) ;;
  esac
  echo "Dependencies for --strict:"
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
  echo; echo -e "\e[1;33mInstall the missing components (--strict):\e[0m"
  [[ -z "$LIB" ]] && echo "  sudo apt install proxychains4"
  print_ns_install_hints
  [[ -z "$MICROSOCKS_BIN" ]] && echo "  sudo apt install microsocks"
  if [[ -z "$TUN_BIN" ]]; then
    cat <<EOT
  tun2socks (not in the Kali repository), pick ONE option:
    a) with Go:
         go install github.com/xjasonlyu/tun2socks/v2@latest
    b) prebuilt tun2socks binary:
         wget https://github.com/xjasonlyu/tun2socks/releases/latest/download/tun2socks-linux-${arch_go}.zip
         unzip tun2socks-linux-${arch_go}.zip
         sudo install -m755 tun2socks-linux-${arch_go} /usr/local/bin/tun2socks
    c) alternative: hev-socks5-tunnel:
         sudo wget -O /usr/local/bin/hev-socks5-tunnel \\
           https://github.com/heiher/hev-socks5-tunnel/releases/latest/download/hev-socks5-tunnel-linux-${arch_hev}
         sudo chmod 755 /usr/local/bin/hev-socks5-tunnel
EOT
  fi
  return 1
}

ssh_check_deps() {      # $1 = mode name
  DEPS_MISSING=0
  echo "Dependencies for $1:"
  if SSH_BIN=$(find_bin ssh); then __ok ssh "$SSH_BIN"; else SSH_BIN=""; __bad ssh; fi
  if [[ "$1" == "--ssh-tun" ]]; then
    check_ns_deps
    if PING_BIN=$(find_bin ping); then __ok ping "$PING_BIN"
    else printf '  \e[33m[--]\e[0m       %-20s %s\n' ping "missing (optional, used to test the tunnel): sudo apt install iputils-ping"; fi
  fi
  [[ $DEPS_MISSING -eq 0 ]] && return 0
  echo; echo -e "\e[1;33mInstall the missing components ($1):\e[0m"
  [[ -z "$SSH_BIN" ]] && echo "  sudo apt install openssh-client"
  [[ "$1" == "--ssh-tun" ]] && print_ns_install_hints
  return 1
}

# Start the user's interactive shell inside namespace ($1) with rcfile ($2);
# remaining arguments = extra environment variables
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
#                 --ssh : `ssh -D` tunnel as a SOCKS5 proxy
# ============================================================================
SSH_CTL="" SSH_CONF=""
ssh_socks_stop() {
  unset LD_PRELOAD
  [[ -n "$SSH_CTL" ]] && env -u LD_PRELOAD ssh -S "$SSH_CTL" -O exit "$SSH_TARGET" >/dev/null 2>&1
  rm -f "$SSH_CONF" "$SSH_CTL"
  [[ -n "$SSH_CTL" ]] && echo "[proxyterminal] SSH tunnel to $SSH_TARGET closed."
  SSH_CTL=""
}

ssh_socks_start() {
  ssh_check_deps --ssh >/dev/null || { ssh_check_deps --ssh; exit 1; }
  local port
  port=$(free_port) || { echo "[!] No free port available" >&2; exit 1; }
  SSH_CTL=$(mktemp -u "${TMPDIR:-/tmp}/pt-ssh.XXXXXX")
  trap ssh_socks_stop EXIT
  trap 'exit 130' INT TERM HUP
  echo "[*] Opening SSH tunnel to $SSH_TARGET (SOCKS5 127.0.0.1:$port)"
  # -f: go to background only AFTER authentication (password/key prompts still work)
  env -u LD_PRELOAD ssh -f -N -M -S "$SSH_CTL" -D "127.0.0.1:$port" \
      -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
      "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$SSH_TARGET" \
    || { SSH_CTL=""; echo "[!] Failed to open the SSH tunnel" >&2; exit 1; }

  SSH_CONF=$(mktemp "${TMPDIR:-/tmp}/proxyterminal-ssh.XXXXXX.conf"); chmod 644 "$SSH_CONF"
  if [[ $SSH_CHAIN -eq 1 ]]; then
    # insert the SSH tunnel as the first hop of the chain from the original file
    awk -v p="$port" '{print} /^\[ProxyList\]/ {print "socks5 127.0.0.1 " p}' "$CONF" >"$SSH_CONF"
    if ! grep -Eq '^[[:space:]]*strict_chain' "$CONF"; then
      echo "[!] WARNING: --ssh-chain only behaves predictably with strict_chain in $CONF" >&2
    fi
  else
    cat >"$SSH_CONF" <<EOC
# generated by proxyterminal for: ssh -D $SSH_TARGET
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
strict_run() {   # runs as root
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
  # random microsocks credentials - so nobody else (other local users, LAN hosts)
  # can use this local SOCKS endpoint and your proxy chain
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
    echo "[proxyterminal] namespace $NS removed."
  }
  trap strict_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  echo "[*] Creating network namespace $NS ($HOSTIP <-> $NSIP)"
  "$IP_BIN" netns add "$NS"
  "$IP_BIN" link add "$VH" type veth peer name "$VN"
  "$IP_BIN" link set "$VN" netns "$NS"
  "$IP_BIN" addr add "$HOSTIP/30" dev "$VH"
  "$IP_BIN" link set "$VH" up
  "$IP_BIN" -n "$NS" addr add "$NSIP/30" dev "$VN"
  "$IP_BIN" -n "$NS" link set "$VN" up
  "$IP_BIN" -n "$NS" link set lo up
  "$IP_BIN" netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true

  # DNS: queries over TCP (options use-vc) -> tun -> proxy
  mkdir -p "/etc/netns/$NS"
  printf 'nameserver %s\noptions use-vc\n' "$DNS" >"/etc/netns/$NS/resolv.conf"

  echo "[*] Starting microsocks under proxychains ($CONF)"
  : >"$WORK/proxychains.log"; chmod 644 "$WORK/proxychains.log"
  "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
    env LD_PRELOAD="$LIB" PROXYCHAINS_CONF_FILE="$CONF" \
    "$MICROSOCKS_BIN" -i "$HOSTIP" -p "$PORT" -u "$SOCKS_USER" -P "$SOCKS_PASS" \
    >>"$WORK/proxychains.log" 2>&1 &
  MS_PID=$!
  for n in $(seq 50); do
    "$SS_BIN" -ltn | grep -q "$HOSTIP:$PORT" && break
    kill -0 "$MS_PID" 2>/dev/null || { cat "$WORK/proxychains.log"; echo "[!] microsocks failed to start" >&2; exit 1; }
    sleep 0.1
  done

  echo "[*] Starting $TUN_KIND in the namespace"
  : >"$WORK/tun.log"; chmod 600 "$WORK/tun.log"
  if [[ "$TUN_KIND" == hev ]]; then
    ( umask 077; : >"$WORK/hev.yml" )      # file holds the password: root-only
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
    # settings in a root-only file instead of argv - the password is not visible in `ps`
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
    kill -0 "$TUN_PID" 2>/dev/null || { cat "$WORK/tun.log"; echo "[!] $TUN_KIND failed to start" >&2; exit 1; }
    sleep 0.1
  done
  "$IP_BIN" -n "$NS" addr add 198.18.0.1/15 dev "$TUN" 2>/dev/null || true
  "$IP_BIN" -n "$NS" link set "$TUN" up
  "$IP_BIN" -n "$NS" route replace default dev "$TUN"

  local RC="$WORK/rc"
  { printf '%s\n' "$COMMON_RC"; cat <<'EOF'; } >"$RC"
unset LD_PRELOAD    # not needed: all traffic already goes through tun -> proxy
proxy-status() {
  echo "Mode         : STRICT (namespace $PT_NS, $PT_TUN_KIND -> microsocks -> proxychains)"
  __pt_ssh_status
  echo "Config file  : $PROXYCHAINS_CONF_FILE"
  echo "Chain mode   : $(__pt_mode)"
  echo "DNS          : $PT_DNS (TCP, via proxy)"
  echo "Proxy:"; __pt_proxies
}
proxy-log() { tail -n 50 -f "$PT_WORK/proxychains.log"; }
proxy-help() {
  cat <<'H'
  proxy-status    - configuration and proxy list
  proxy-ip        - external IP (via proxy)
  proxy-log       - follow the proxychains log (chain connections)
  exit            - leave (the namespace will be removed)
H
}
__pt_set_prompt "PROXY-STRICT${PT_SSH_TARGET:+:ssh}:$(__pt_mode)"
printf '\e[1;35m=== proxyterminal --strict ===\e[0m  TCP traffic of EVERY program (incl. Go) via proxychains\n'
proxy-status
cat <<'N'
Limitations:
  * UDP (QUIC, nmap -sU) and ICMP (ping, traceroute) do not work - SOCKS/microsocks does not carry UDP
  * nmap -sS/-O (raw packets) gives wrong results -> use: nmap -sT -Pn -n ...
  * sudo in this terminal also goes through the proxy (the namespace covers root)
Type proxy-help to list helper commands.
N
EOF
  chmod 644 "$RC"

  echo "[*] Ready. Starting shell as $U"
  ns_user_shell "$NS" "$RC" PROXYTERMINAL=strict PROXYCHAINS_CONF_FILE="$CONF" \
    PT_NS="$NS" PT_WORK="$WORK" PT_TUN_KIND="$TUN_KIND" PT_DNS="$DNS" \
    PT_SSH_TARGET="${PT_SSH_TARGET:-}" PT_SSH_CHAIN="${PT_SSH_CHAIN:-}"
}

# ============================================================================
#            --ssh-tun : layer-3 VPN via `ssh -w` in a namespace
# ============================================================================
sshtun_remote_help() {   # $1 = tun number on the server, $2 = server tunnel address, $3 = local address
  cat <<EOT
  ----------------------------------------------------------------------------
  On the SERVER (as root) the following must be configured:
    1) /etc/ssh/sshd_config:   PermitTunnel point-to-point
       (root login: PermitRootLogin prohibit-password)  ->  systemctl restart ssh
       If you log in as a regular user, create the device beforehand:
         ip tuntap add dev tun$1 mode tun user <USERNAME>
    2) After the tunnel is up (tun$1 appears on the server):
         ip addr add $2 peer $3 dev tun$1
         ip link set tun$1 up
         sysctl -w net.ipv4.ip_forward=1
         iptables -t nat -A POSTROUTING -s $3/32 -o <OUTGOING_INTERFACE> -j MASQUERADE
       (OUTGOING_INTERFACE: ip route get 1.1.1.1 | grep -o 'dev [^ ]*')
  Details and automatic/persistent setup: SSH-TUN.md
  ----------------------------------------------------------------------------
EOT
}

sshtun_run() {   # runs as root
  local U="${SUDO_USER:-root}" UH
  UH=$(getent passwd "$U" | cut -d: -f6)
  local NS="pt$$" LN n
  local LOCAL_IP="${PT_TUN_LOCAL:-10.99.0.2}" PEER_IP="${PT_TUN_PEER:-10.99.0.1}"
  local DNS="${PT_DNS:-1.1.1.1}" RN="$SSHTUN_REMOTE"
  for n in $(seq 10 99); do
    "$IP_BIN" link show "tun$n" >/dev/null 2>&1 || { LN=$n; break; }
  done
  [[ -n "${LN:-}" ]] || { echo "[!] No free tun number available" >&2; exit 1; }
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
    echo "[proxyterminal] ssh -w tunnel and namespace $NS removed."
  }
  trap sshtun_cleanup EXIT
  trap 'exit 130' INT TERM HUP

  echo "[*] Creating namespace $NS and device tun$LN (owner: $U)"
  "$IP_BIN" netns add "$NS"
  "$IP_BIN" -n "$NS" link set lo up
  "$IP_BIN" netns exec "$NS" sysctl -qw net.ipv6.conf.all.disable_ipv6=1 2>/dev/null || true
  "$IP_BIN" tuntap add dev "tun$LN" mode tun user "$U"
  mkdir -p "/etc/netns/$NS"
  printf 'nameserver %s\n' "$DNS" >"/etc/netns/$NS/resolv.conf"

  echo "[*] Connecting: ssh -w $LN:$RN $SSHTUN_TARGET"
  sshtun_remote_help "$RN" "$PEER_IP" "$LOCAL_IP"
  # ssh runs as the user (their keys/agent) in the MAIN namespace -
  # its own TCP connection to the server uses the normal network
  "$SETPRIV_BIN" --reuid="$(id -u "$U")" --regid="$(id -g "$U")" --init-groups \
    env HOME="$UH" USER="$U" LOGNAME="$U" ${SSH_AUTH_SOCK:+SSH_AUTH_SOCK="$SSH_AUTH_SOCK"} \
    ssh -f -N -M -S "$CTL" -w "$LN:$RN" -o Tunnel=point-to-point \
        -o ExitOnForwardFailure=yes -o ServerAliveInterval=30 -o ServerAliveCountMax=3 \
        "${SSH_OPTS[@]+"${SSH_OPTS[@]}"}" "$SSHTUN_TARGET" \
    || { echo "[!] ssh -w failed (PermitTunnel? permissions for tun$RN on the server?)" >&2; exit 1; }

  # wait until ssh actually opens the local tun$LN (fdinfo: "iff: tun$LN")
  local attached=0
  for n in $(seq 100); do
    if grep -qs "^iff:[[:space:]]*tun$LN\$" /proc/[0-9]*/fdinfo/* 2>/dev/null; then attached=1; break; fi
    sleep 0.1
  done
  [[ $attached -eq 1 ]] || { echo "[!] ssh did not attach to tun$LN (server rejected the tunnel?)" >&2; exit 1; }

  # move the attached tun into the namespace and set up routing
  "$IP_BIN" link set "tun$LN" netns "$NS"
  "$IP_BIN" -n "$NS" addr add "$LOCAL_IP" peer "$PEER_IP" dev "tun$LN"
  "$IP_BIN" -n "$NS" link set "tun$LN" up
  "$IP_BIN" -n "$NS" route replace default via "$PEER_IP" dev "tun$LN"

  echo "[*] Checking the other end of the tunnel ($PEER_IP)..."
  local ok_peer=0 ok_net=0
  for n in 1 2 3 4 5 6 7 8 9 10; do
    if "$IP_BIN" netns exec "$NS" ping -c1 -W1 "$PEER_IP" >/dev/null 2>&1; then ok_peer=1; break; fi
  done
  if [[ $ok_peer -eq 1 ]]; then
    echo -e "  \e[32m[OK]\e[0m server responds through the tunnel"
    "$IP_BIN" netns exec "$NS" ping -c1 -W3 1.1.1.1 >/dev/null 2>&1 && ok_net=1
    if [[ $ok_net -eq 1 ]]; then echo -e "  \e[32m[OK]\e[0m internet via the server works"
    else echo -e "  \e[33m[!]\e[0m no internet via the server - check ip_forward and MASQUERADE (step 2)"; fi
  else
    echo -e "  \e[33m[!]\e[0m $PEER_IP does not respond - configure the server as described above."
    echo "      The terminal will open anyway; traffic starts working once the server is ready."
  fi

  local RC="$WORK/rc"
  { printf '%s\n' "$COMMON_RC"; cat <<'EOF'; } >"$RC"
unset LD_PRELOAD
proxy-status() {
  echo "Mode         : SSH-TUN (ssh -w, layer-3 VPN, namespace $PT_NS)"
  echo "Server       : $PT_SSHTUN_TARGET (tun$PT_TUN_REMOTE_N)"
  echo "Addresses    : local $PT_TUN_LOCAL  <->  server $PT_TUN_PEER (local tun$PT_TUN_LN)"
  echo "DNS          : $PT_DNS"
  ip route
}
proxy-check() { ping -c1 -W2 "$PT_TUN_PEER" && ping -c1 -W3 1.1.1.1; }
proxy-help() {
  cat <<'H'
  proxy-status    - tunnel parameters and routing table
  proxy-check     - ping the server through the tunnel and the internet via it
  proxy-ip        - external IP (should be the server's IP)
  exit            - leave (tunnel and namespace will be removed)
H
}
__pt_set_prompt "SSH-TUN:$PT_SSHTUN_TARGET"
printf '\e[1;35m=== proxyterminal --ssh-tun ===\e[0m  all IP traffic (TCP/UDP/ICMP) via ssh -w\n'
proxy-status
echo "Type proxy-help to list helper commands."
EOF
  chmod 644 "$RC"

  echo "[*] Ready. Starting shell as $U"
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
  [[ $rc -eq 0 ]] && echo "All dependencies are available." || echo "Some dependencies are missing (see above)."
  exit $rc
fi

if [[ -n "${PROXYTERMINAL:-}" && $STRICT_ROOT -eq 0 && $SSHTUN_ROOT -eq 0 ]]; then
  echo "[!] You are already inside proxyterminal ($PROXYTERMINAL) - exit it first." >&2; exit 1
fi

# --- --ssh-tun ---------------------------------------------------------------
if [[ -n "$SSHTUN_TARGET" ]]; then
  ssh_check_deps --ssh-tun >/dev/null || { ssh_check_deps --ssh-tun; exit 1; }
  if [[ $SSHTUN_ROOT -eq 0 && $EUID -ne 0 ]]; then
    echo "[*] --ssh-tun mode needs root (namespace, tun) - re-running via sudo"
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

# --- --ssh (works with the default mode and --strict) ----------------------------
if [[ -n "$SSH_TARGET" && $STRICT_ROOT -eq 0 ]]; then
  if [[ $STRICT -eq 1 ]]; then
    # check --strict BEFORE opening the tunnel
    strict_check_deps >/dev/null || { strict_check_deps; echo; echo "[!] --strict mode unavailable." >&2; exit 1; }
  fi
  ssh_socks_start
fi

# --- --strict ----------------------------------------------------------------
if [[ $STRICT -eq 1 ]]; then
  if [[ $STRICT_ROOT -eq 0 ]]; then
    strict_check_deps >/dev/null || { strict_check_deps; echo; echo "[!] --strict mode unavailable - install the components above." >&2; exit 1; }
    if [[ $EUID -ne 0 ]]; then
      echo "[*] --strict mode needs root (namespace, tun) - re-running via sudo"
      # no exec: an SSH tunnel may still need closing afterwards
      sudo env PT_USER_PATH="$PATH" PT_TUN2SOCKS="$TUN_BIN" PT_DNS="${PT_DNS:-}" \
        TERM="${TERM:-xterm}" PT_SSH_TARGET="${PT_SSH_TARGET:-}" PT_SSH_CHAIN="${PT_SSH_CHAIN:-}" \
        "$SELF" --strict-root -f "$CONF" || true
      exit 0
    fi
    PT_USER_PATH="${PT_USER_PATH:-$PATH}"
  else
    [[ $EUID -eq 0 ]] || { echo "[!] --strict-root requires root" >&2; exit 1; }
    [[ -n "${PT_DNS:-}" ]] || unset PT_DNS
    strict_check_deps >/dev/null || { strict_check_deps; exit 1; }
  fi
  strict_run
  exit 0
fi

# ============================================================================
#                      DEFAULT MODE (LD_PRELOAD)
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
# re-apply LD_PRELOAD (in case .bashrc changed it)
case ":${LD_PRELOAD:-}:" in
  *":$PROXYTERMINAL_LIB:"*) ;;
  *) export LD_PRELOAD="$PROXYTERMINAL_LIB${LD_PRELOAD:+:$LD_PRELOAD}" ;;
esac

# --- warning for binaries that LD_PRELOAD does NOT cover ------------------------
declare -A __PT_CACHE=()
__pt_is_static() {          # 0 = static (e.g. Go) -> traffic will NOT go via proxy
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
  while (( i < ${#w[@]} )); do          # skip sudo/env/VAR=... /options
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
    printf '\e[1;31m[proxyterminal] WARNING: %s is statically linked (e.g. Go) -> its traffic will BYPASS the proxy!\e[0m\n' "$cmd" >&2
    printf '\e[1;31m                Use its own proxy option (e.g. -proxy socks5://...) or --strict mode.\e[0m\n' >&2
  fi
  if [[ "${w[0]}" == "sudo" ]]; then
    printf '\e[33m[proxyterminal] sudo clears LD_PRELOAD -> use: proxy-sudo %s ...\e[0m\n' "$cmd" >&2
  fi
}
trap '__pt_preexec' DEBUG

proxy-status() {
  __pt_ssh_status
  echo "Config file  : $PROXYCHAINS_CONF_FILE"
  echo "Library      : $PROXYTERMINAL_LIB"
  echo "Chain mode   : $(__pt_mode)"
  echo "Proxy:"; __pt_proxies
}
noproxy() {                # run a single command WITHOUT the proxy
  env -u LD_PRELOAD -u PROXYCHAINS_CONF_FILE "$@"
}
proxy-sudo() {             # sudo while keeping the proxy
  sudo env LD_PRELOAD="$LD_PRELOAD" PROXYCHAINS_CONF_FILE="$PROXYCHAINS_CONF_FILE" \
    ${PROXYCHAINS_QUIET_MODE:+PROXYCHAINS_QUIET_MODE=1} "$@"
}
proxy-help() {
  cat <<'H'
  proxy-status    - show configuration and proxy list
  proxy-ip        - check external IP (via proxy)
  proxy-sudo CMD  - run CMD as root, keeping the proxy
  noproxy CMD     - run CMD bypassing the proxy
  exit            - leave the proxy terminal
H
}

__pt_set_prompt "PROXY${PT_SSH_TARGET:+:ssh}:$(__pt_mode)"
printf '\e[1;35m=== proxyterminal ===\e[0m  all TCP + DNS traffic via proxychains\n'
proxy-status
cat <<'N'
Limitations (inherent to proxychains, not this script):
  * TCP only; UDP/ICMP (ping, traceroute, nmap -sS/-sU/-O) do NOT go via the proxy
    -> for nmap use: nmap -sT -Pn -n ...
  * static binaries (many Go tools: nuclei, httpx, subfinder, ffuf...)
    ignore LD_PRELOAD -> you will be warned; full coverage: --strict
Type proxy-help to list helper commands.
N
EOF

export PROXYTERMINAL_RC="$RC"
export LD_PRELOAD="$LIB${LD_PRELOAD:+:$LD_PRELOAD}"
if [[ -n "$SSH_TARGET" ]]; then
  bash --rcfile "$RC" -i || true      # no exec: close the SSH tunnel on exit
  exit 0
fi
exec bash --rcfile "$RC" -i
