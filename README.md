# proxyterminal

Interaktywna powłoka bash dla Kali Linux, w której **cały ruch sieciowy każdej uruchomionej
komendy** idzie przez proxy – z użyciem pliku konfiguracyjnego proxychains4
(`/etc/proxychains4.conf`) albo tunelu SSH.

## Tryby

| Tryb | Jak działa | Co przechodzi przez proxy | Root |
|---|---|---|---|
| domyślny | `LD_PRELOAD` libproxychains dla powłoki i wszystkich procesów potomnych | TCP + DNS programów dynamicznie linkowanych (statyczne binarki Go są wykrywane i ostrzegane) | nie |
| `--strict` | network namespace + `tun2socks` → `microsocks` uruchomiony pod proxychains | TCP z **każdego** programu, także Go (nuclei, httpx, ffuf…) | tak |
| `--ssh user@host` | `ssh -D` (SOCKS5) jako proxy, łączy się z trybem domyślnym i `--strict`; `--ssh-chain` = SSH jako pierwsze ogniwo łańcucha | jw. | nie* |
| `--ssh-tun user@host` | VPN warstwy 3 przez `ssh -w` w osobnym namespace | TCP, UDP, ICMP – wszystko | tak (+ root na serwerze) |

\* poza połączeniem z `--strict`

## Użycie

```bash
./proxyterminal.sh                          # terminal przez proxychains
./proxyterminal.sh -q                       # bez logów proxychains
./proxyterminal.sh -f moj.conf              # inny plik konfiguracyjny
./proxyterminal.sh -c "curl ifconfig.me"    # pojedyncza komenda
./proxyterminal.sh --strict                 # pełne przechwytywanie TCP (sudo)
./proxyterminal.sh --ssh user@vps           # przez tunel SSH
./proxyterminal.sh --ssh-tun root@vps       # VPN przez ssh -w (patrz SSH-TUN.md)
./proxyterminal.sh --check-deps             # sprawdź zależności
./proxyterminal.sh -h
```

W terminalu: `proxy-status`, `proxy-ip`, `proxy-help` (oraz `proxy-sudo`, `noproxy`, `proxy-log`, `proxy-check` zależnie od trybu).

## Zależności

- zawsze: `proxychains4`
- `--strict`: `microsocks` (`sudo apt install microsocks`), `tun2socks`
  (`go install github.com/xjasonlyu/tun2socks/v2@latest`) lub `hev-socks5-tunnel`, `iproute2`, `util-linux`
- `--ssh` / `--ssh-tun`: `openssh-client`

`--check-deps` wypisze brakujące elementy i polecenia instalacji.

## Ograniczenia

- Proxy SOCKS/proxychains przenoszą tylko TCP: `ping`, `traceroute`, `nmap -sS/-sU/-O` nie idą przez proxy
  (dla nmap używaj `nmap -sT -Pn -n`). Wyjątek: `--ssh-tun`.
- Tryby bez namespace nie blokują wycieków – to wygoda, nie gwarancja anonimowości.

Konfiguracja serwera i ręczne ustawienie routingu dla `ssh -w`: [SSH-TUN.md](SSH-TUN.md).

## Licencja

[MIT](LICENSE)
