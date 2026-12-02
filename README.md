# proxyterminal

An interactive bash shell for Kali Linux in which **all network traffic of every command you run**
goes through a proxy – using the proxychains4 configuration file (`/etc/proxychains4.conf`)
or an SSH tunnel.

## Modes

| Mode | How it works | What goes through the proxy | Root |
|---|---|---|---|
| default | `LD_PRELOAD` of libproxychains for the shell and all its child processes | TCP + DNS of dynamically linked programs (static Go binaries are detected and you get a warning) | no |
| `--strict` | network namespace + `tun2socks` → `microsocks` running under proxychains | TCP from **every** program, including Go tools (nuclei, httpx, ffuf…) | yes |
| `--ssh user@host` | `ssh -D` (SOCKS5) as the proxy; combines with the default mode and `--strict`; `--ssh-chain` = SSH as the first hop of the chain | same as above | no* |
| `--ssh-tun user@host` | layer-3 VPN via `ssh -w` in a separate namespace | TCP, UDP, ICMP – everything | yes (+ root on the server) |

\* except when combined with `--strict`

## Usage

```bash
./proxyterminal.sh                          # terminal via proxychains
./proxyterminal.sh -q                       # no proxychains logs
./proxyterminal.sh -f my.conf               # different config file
./proxyterminal.sh -c "curl ifconfig.me"    # single command
./proxyterminal.sh --strict                 # full TCP capture (sudo)
./proxyterminal.sh --ssh user@vps           # via an SSH tunnel
./proxyterminal.sh --ssh user@vps --ssh-port 2222   # SSH server on a non-standard port
./proxyterminal.sh --ssh-tun root@vps       # VPN via ssh -w (see SSH-TUN.md)
./proxyterminal.sh --check-deps             # check dependencies
./proxyterminal.sh -h
```

Inside the terminal: `proxy-status`, `proxy-ip`, `proxy-help` (plus `proxy-sudo`, `noproxy`, `proxy-log`, `proxy-check` depending on the mode).

## Dependencies

- always: `proxychains4`
- `--strict`: `microsocks` (`sudo apt install microsocks`), `tun2socks`
  (`go install github.com/xjasonlyu/tun2socks/v2@latest`) or `hev-socks5-tunnel`, `iproute2`, `util-linux`
- `--ssh` / `--ssh-tun`: `openssh-client`

`--check-deps` lists missing components together with the commands to install them.

## Limitations

- SOCKS proxies / proxychains carry TCP only: `ping`, `traceroute`, `nmap -sS/-sU/-O` do not go through the proxy
  (for nmap use `nmap -sT -Pn -n`). Exception: `--ssh-tun`.
- The modes do not block leaks – this is a convenience tool, not an anonymity guarantee.

Server setup and manual routing configuration for `ssh -w`: [SSH-TUN.md](SSH-TUN.md).

## License

[MIT](LICENSE)
