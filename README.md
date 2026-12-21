# 🦅 Eagle VLESS + TLS

**English** | [فارسی](README.fa.md)

A single Bash script that installs and manages a personal VLESS + WebSocket + TLS server with Xray-core and Nginx. It is shared for **educational and development use**.

## Features
- VLESS over WebSocket + TLS on ports `2053`, `2096`, `8443`, `2087`
- Multiple domains, with certificates that renew automatically
- Web panel with QR codes, and a subscription link
- Config names like `Arash-🇫🇮-Batman` (server country flag and a hero name)
- Terminal menu with a health check
- Nginx built from source; main downloads are pinned and checksum-checked

| Terminal menu | Web panel |
|---|---|
| ![Terminal menu](docs/menu.png) | ![Web panel](docs/panel.png) |

## Requirements
- A fresh VPS with root access and systemd, using `apt` or `dnf` (Debian/Ubuntu recommended; RHEL-type systems are untested)
- A domain or subdomain whose `A` record points to the server
- On Cloudflare, the record set to **DNS only** (grey cloud)
- Open TCP ports: `80`, `443`, `2083`, `2053`, `2096`, `8443`, `2087`

Do not install it next to another panel (such as 3X-UI) or web server, because ports and services will clash.

## Install
Replace `YOUR_USERNAME` with the repository owner.
```bash
wget https://raw.githubusercontent.com/YOUR_USERNAME/eagle-vless-tls/main/eagle-vless-tls.sh
less eagle-vless-tls.sh          # read it before running it as root
sudo bash eagle-vless-tls.sh
```
Choose **1**, enter your domain, and wait (building Nginx takes several minutes). Then choose **7** to check the server and **3** to see your links.

## Connect
Copy the subscription link into a VLESS client (for example v2rayN, v2rayNG or Streisand) and update the subscription. You can also scan a QR code in the panel.

## Menu
| Key | Action |
|---|---|
| 1 / 2 | Install or reinstall / change domains |
| 3 / 4 | Panel and subscription links / all connection links |
| 5 / A | TLS fingerprint / custom address |
| 6 / 7 | Renew certificates / health check |
| 8 / 9 | Restart and re-apply / update Xray and geo data |
| N | Rebuild Nginx |
| R | Reset UUID and secret links |
| X | Uninstall |

## Troubleshooting
| Problem | What to check |
|---|---|
| Xray is not running | `journalctl -u xray -n 30 --no-pager` |
| No certificate | DNS points to the server, no CDN proxy, port 80 open |
| All configs time out | Run the health check, then check your provider's firewall |
| Flag shows as `FI` | Normal on Windows, which often lacks flag emojis |

## Security notes
- Your panel URL, subscription link and UUID are passwords. Never post them in issues or screenshots. If one leaks, use **R**.
- The server looks up its country once through `ipinfo.io` or `ifconfig.co`.
- Xray marks WebSocket transport as deprecated; a future version may need XHTTP.
- Pinned versions do not update themselves. Check for security releases.

## Disclaimer
For learning and development. Follow the laws and your hosting provider's terms. There is no warranty, and you use it at your own risk.

## License
[MIT](LICENSE) © 2026 Arash
