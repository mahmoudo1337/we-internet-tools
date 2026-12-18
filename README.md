# we-internet-tools

Find out **why your home internet is slow** and **what is eating your monthly quota**, using nothing but a PC (Linux or Windows) and your ISP's router.

Built for WE (Egypt) VDSL lines with a Huawei ISP router (tested on the **DN8245V-56**), but most of it works on any line, and the usage logger works on other Huawei routers with a small config change.

> **بالعربي:** سكريبتات بتراقب النت في البيت، على لينكس أو ويندوز: واحد بيقيس البطء كل 5 ثواني ويقولك المشكلة عندك ولا عند WE، والتاني بيقرا عدّاد الراوتر كل دقيقة ويقولك الباقة راحت فين، بيوم وبساعة، وبيبعتلك تنبيه لو جهاز بيسحب نت كتير. فيه كمان صفحة Dashboard بتتحدّث لوحدها. لو على ويندوز، شوف [Windows](#windows).

---

## What's in here

| Tool | What it answers |
|---|---|
| **Connection monitor** (`internet-monitor.sh`) | "The internet is slow. Is it my house, my line, or WE?" |
| **Usage logger** (`internet-usage.sh`) | "How much did the whole house use, minute by minute, and how much of it was this PC?" |
| **Heavy-use alert** (built into the logger) | "Something has been downloading fast for 5 minutes. Go check the TV." |
| **Dashboard** (`dashboard/index.html`) | Quota used/left, daily and hourly charts, run-out date |
| **Usage report** (`internet-usage-report.sh`) | The same numbers as a quick terminal table |

### The story behind it

These tools came out of chasing two real problems on one WE line (100/10 Mbps, 500 GB quota):

1. **"Slow but connected" evenings.** The monitor showed ping jumping to 400–800 ms with 0% packet loss whenever a phone started backing up photos while charging. The 10 Mbps upload was full, and everything else queued behind it (*bufferbloat*). Capping each phone's upload at 4 Mbps in the router's QoS settings fixed it. A second, separate slowdown turned out to be WE's own evening congestion to Cloudflare, which nothing at home can fix.
2. **The quota running out mid-month.** The router can't show usage per device, so the logger splits it into "this PC" and "everything else". The minute-by-minute data showed nights where other devices pulled a steady **~20 Mbps for hours**. A live test found it: the OSN+ app on a 4K LG TV was streaming at **~36 Mbps (~16 GB/hour)** while set to "up to 1080p". Fully restarting the app dropped it to **~6.7 Mbps (~3 GB/hour)** at the same setting. Those nights alone cost 25–30 GB.

---

## Requirements

On Windows? Skip to [Windows](#windows).

- Linux with **systemd** (runs as user services, no root needed)
- `bash`, `gawk`, `curl`, `iproute2` for the usage logger; `notify-send` (libnotify) for the alert
- `ping`, `traceroute`, `dig`, `mtr` for the connection monitor
- For the usage logger: the router's **admin** username and password, and a Huawei router with the WAN information page (see [Router compatibility](#router-compatibility))

Fedora:

```bash
sudo dnf install curl gawk iputils traceroute bind-utils mtr libnotify
```

Ubuntu / Debian:

```bash
sudo apt install curl gawk iputils-ping traceroute dnsutils mtr-tiny libnotify-bin
```

## Install

```bash
git clone https://github.com/mahmoudo1337/we-internet-tools.git ~/we-internet-tools
cd ~/we-internet-tools
./install.sh            # both tools
# ./install.sh usage    # usage logger only
# ./install.sh monitor  # connection monitor only
```

The installer:

1. Asks for the router's admin login and saves it to `~/.config/internet-usage/router.conf` (mode 600, readable only by you), then tests it.
2. Creates `~/.config/internet-usage/quota.conf` from the example. **Edit it** to match your package (see [Quota tracking](#quota-tracking)).
3. Installs and starts `internet-usage.service` and `internet-monitor.service` as systemd user services, pointing at this folder.

The services run while you're logged in. To keep them running after you log out:

```bash
loginctl enable-linger "$USER"
```

Check they're running:

```bash
systemctl --user status internet-usage internet-monitor
```

---

## Windows

> **Beta.** The Windows versions are line-by-line ports of the Linux scripts, but they haven't been run on a real Windows PC yet. If something fails, please open an issue with the error message.

The `windows/` folder has PowerShell versions of the usage logger (with the alert and the dashboard) and the connection monitor. They write **the same log files in the same format**, so everything in this README about reading the logs and the dashboard applies. There's no terminal report on Windows; use the dashboard.

**Requirements:** Windows 10 (version 1803 or later) or Windows 11. Everything used is built in: Windows PowerShell 5.1, `curl.exe`, and the networking cmdlets. PowerShell 7 also works.

**Install:** download the repo (green **Code** button → **Download ZIP**, then extract it, or `git clone`), open **PowerShell** in the extracted folder, and run:

```powershell
powershell -ExecutionPolicy Bypass -File windows\install.ps1
# ... -File windows\install.ps1 usage      usage logger only
# ... -File windows\install.ps1 monitor    connection monitor only
```

The installer:

1. Asks for the router's admin login and saves it to `%USERPROFILE%\.config\internet-usage\router.conf`. The password is encrypted with Windows DPAPI, so only your Windows account on this PC can decrypt it. Then it tests the login.
2. Creates `quota.conf` in the same folder from the example. **Edit it** to match your package: `notepad $HOME\.config\internet-usage\quota.conf`.
3. Creates two scheduled tasks, **WE Internet Usage** and **WE Internet Monitor**, that start hidden every time you sign in, and starts them now. You can see them in Task Scheduler.

If registering the tasks fails with "Access is denied", run PowerShell as administrator and try again.

**Use it:**

```powershell
start $HOME\internet-usage-dashboard\index.html        # dashboard (appears within a few minutes)
Get-Content $HOME\internet-monitor.log -Wait -Tail 20  # watch the monitor live
powershell -ExecutionPolicy Bypass -File windows\internet-usage.ps1 -Test   # test the router login
```

Heavy-use alerts show up as a Windows notification from a small tray icon.

**Differences from Linux:**

- The monitor saves `tracert` snapshots instead of `mtr` (Windows has no `mtr`).
- Hop latency comes from the same "TTL expired" probes `tracert` uses, timed by the script.
- Timestamps in the monitor log end with the UTC offset (e.g. `+02:00`) instead of a time zone name.
- Settings live in `%USERPROFILE%\.config\internet-usage\`, logs in `%USERPROFILE%`.

**Uninstall:**

```powershell
powershell -ExecutionPolicy Bypass -File windows\install.ps1 uninstall
```

Logs and settings are kept; delete `$HOME\internet-usage.log`, `$HOME\internet-monitor.log`, `$HOME\internet-monitor-events.log`, `$HOME\internet-usage-dashboard` and `$HOME\.config\internet-usage` to remove everything.

---

## Usage logger

`bin/internet-usage.sh` signs in to the router once a minute, reads the internet connection's byte and packet counters from the WAN Information page, signs out, and appends one line to `~/internet-usage.log`:

```
2026-12-18 05:53:34 secs=63 down=185006171 up=2104331 pc_down=788123 pc_up=901233 ok
```

| Field | Meaning |
|---|---|
| `secs` | Seconds since the previous reading |
| `down` / `up` | Bytes the **whole house** downloaded / uploaded in that interval |
| `pc_down` / `pc_up` | Bytes **this PC's** network interface received / sent |
| flag | `ok` exact · `est` estimated across a gap (PC asleep) · `reset` router restarted |

"Other devices" is `down − pc_down`. Note that the PC's counters also include traffic between devices inside the house, so "other devices" is a slight underestimate, never an overestimate.

### How it gets exact numbers from a router that wasn't built for this

- **32-bit counters.** The router's byte counters wrap at 4 GiB, which takes about 5 minutes at full download speed. Reading every minute and adding up the differences keeps the total exact.
- **Gaps.** When the PC sleeps, a reading can be hours apart and the byte counter may have wrapped several times. The packet counters take months to wrap, so the logger uses them (times the average bytes per packet it has measured) to work out how many wraps happened. These intervals are flagged `est`.
- **Router restarts** reset the counters. The logger detects that from the packet counter going backwards and flags the interval `reset`.
- **Don't trust UPnP.** The router's UPnP traffic counters looked plausible but were wrong. The WAN page counters were verified with a 25 MB test download.
- **Sign-in failures.** If a sign-in fails (wrong password, or someone else is logged in to the router page), it waits 10 minutes before trying again, so a bad password can't get the admin account locked.

Test the router login on its own:

```bash
bin/internet-usage.sh --test
```

### Heavy-use alert

The logger sends a desktop notification when **other devices** (everything except this PC) download faster than **12 Mbps** in **5 of the last 6 minutes**, then stays quiet for an hour. One 1080p stream is about 5–7 Mbps; 4K, several streams at once, or a big download goes well over 12.

Replayed over a week of real data, it fired only for a streaming app stuck in 4K and for two large downloads, and stayed quiet on normal evenings. Tune it at the top of `internet-usage.sh`:

```bash
ALERT_MBPS=12
ALERT_WINDOW=6          # minutes looked at
ALERT_MIN_HIGH=5        # of which this many must be over ALERT_MBPS
ALERT_COOLDOWN=3600     # seconds between alerts
```

Alerts are also written to the service's journal: `journalctl --user -u internet-usage | grep alert`.

### Dashboard

Every 5 minutes the logger runs `bin/internet-usage-dashboard.sh`, which turns the log into `~/internet-usage-dashboard/data.js` and copies `dashboard/index.html` next to it. Open it in a browser:

```bash
xdg-open ~/internet-usage-dashboard/index.html
```

It shows:

- **A meter** with the GB you have left, styled like a utility meter, and one sentence saying whether it lasts until renewal or the date it runs out at your 7-day pace.
- **A pace ruler** for the quota cycle: how much of the quota is used against how much of the month has gone. If the bar is past the "today" line, you're ahead of pace.
- **Your daily budget**: how many GB a day make the rest last, next to your recent average.
- **Daily chart** for the cycle (e.g. 7th to 6th), split into other devices and this PC, with a line for the even pace. Arrows move between cycles.
- **Hourly chart** for any day you pick, with a reference line at ~3 GB/hour (one 1080p stream). Hover for GB and average Mbps per hour.
- **A logbook** of every day in the cycle.

It refreshes its data every minute without reloading, follows your light/dark theme, works with the keyboard, and fits a phone screen. Everything stays on your PC (the page only fetches its font from Google Fonts, and falls back to a system font offline).

### Usage report

```bash
bin/internet-usage-report.sh       # last 14 days
bin/internet-usage-report.sh 30    # last 30 days
```

Prints a daily table (whole house, this PC, other devices, how much of each day was measured exactly), monthly totals, and the quota line. Handy as an alias:

```bash
alias internet-usage="$HOME/we-internet-tools/bin/internet-usage-report.sh"
```

### Quota tracking

`~/.config/internet-usage/quota.conf`:

```bash
QUOTA_GB=500                         # your package size
RENEW_DAY=7                          # day of the month it renews
BASE_USED_GB=30                      # what the WE app showed as used...
BASE_TIME="2026-12-07 20:51:00"      # ...at this time
```

If you start logging mid-cycle, put the WE app's "used" reading and the time you read it in `BASE_USED_GB` / `BASE_TIME`; the dashboard adds everything logged after that. It's ignored once the next cycle starts.

**WE's "GB" is really GiB** (1024 × 1024 × 1024 bytes). That's about 7% more than a decimal GB, so a tool counting decimal GB looks 7% worse than the app. The dashboard uses WE's unit and matched the app to within ~2 GB. The terminal report still uses decimal GB.

---

## Connection monitor

`bin/internet-monitor.sh` runs a round of tests every ~5 seconds and writes one line per round to `~/internet-monitor.log`:

| Test | Target | What it tells you |
|---|---|---|
| `GATEWAY` | your router | Wi-Fi / LAN problems |
| `HOP2` | WE's first router (via traceroute probes) | Your own line. **High latency here with 0% loss = your upload is full** |
| `HOP3` | WE's second router | Problems just inside WE |
| `PING` | 1.1.1.1 | Internet reachability (Cloudflare) |
| `PING2` | 8.8.8.8 | Second provider, so one bad route doesn't look like an outage |
| `DNS` | system resolver | Can names be looked up at all |
| `DNS_ROUTER` | router → WE's DNS (uncached name) | WE's DNS speed / failures |
| `DNS_1111` | 1.1.1.1 directly | Cloudflare DNS, bypassing WE |
| `HTTPS` | cloudflare.com `/cdn-cgi/trace` | Real connection + TLS time (uses a ~200-byte page, so the check itself barely touches your quota) |
| `RX` / `TX` | this PC's interface counters | Whether this PC was the one downloading/uploading |

When anything fails or ping goes over 200 ms, it saves an `mtr` hop-by-hop snapshot to `~/internet-monitor-events.log` (at most once a minute). It also notes when your public IP changes.

Watch it live:

```bash
tail -f ~/internet-monitor.log
```

### Reading it

| You see | It means | Fix |
|---|---|---|
| `HOP2` latency 100–800 ms, 0% loss, ping high everywhere | **Upload saturation (bufferbloat).** A device is filling your upload: phone backups, cloud sync, a video upload. Check `TX` to see if it's this PC | Cap upload per device in the router (QoS / Class Policing), or schedule backups |
| `HOP2` normal, but `CONNECT` times to Cloudflare jump to ~0.25 s and `DNS_1111` rises in the evening, while `PING2` (8.8.8.8) stays normal | **WE's evening congestion** towards Cloudflare | Nothing to fix at home. Prefer 8.8.8.8 DNS in the evening |
| `DNS_ROUTER=FAIL` but `DNS_1111` OK | **WE's DNS is failing** | Set DNS to 8.8.8.8 / 1.1.1.1 on your devices or router |
| `GATEWAY` slow or failing | Problem **inside your house** (Wi-Fi, cable, router) | Move closer, use a cable, restart the router |
| Everything after `GATEWAY` fails | The line or WE is down | Call WE with the timestamps |

Tip: mark manual router reboots in the log so you remember them later:

```bash
alias router-reboot='echo "$(date "+%Y-%m-%d %H:%M:%S.%3N %Z") | MANUAL ROUTER REBOOT" >> ~/internet-monitor.log'
```

> **A lesson learned:** an earlier version fetched the full cloudflare.com homepage (1.36 MB) every few seconds as its HTTPS test. That's about **15 GB a day** of quota spent on monitoring. It now fetches a ~200-byte page instead. If you write your own monitor, check what your tests download.

---

## Router compatibility

The usage logger talks to Huawei's web interface: it gets a token from `/asp/GetRandCount.asp`, logs in at `/login.cgi`, reads the `WANStats(...)` entries from the WAN Information page, and logs out.

- **Tested:** Huawei **DN8245V-56** supplied by WE (Egypt). The WAN page is `html/bbsp/waninfo/waninfo_tedata.asp`.
- **Other Huawei ISP routers** (e.g. the HG8245 / EG8145 families) may use the same login flow with a different WAN page name, for example `html/bbsp/waninfo/waninfo.asp`. This is untested. Log in to your router in a browser, open the WAN information page, and copy its path from the address bar or the page's frame source. If it works on your router, please open an issue with the model and page path.
- **Router not at 192.168.1.1?** Set it in `router.conf`.

Overrides go in `~/.config/internet-usage/router.conf`:

```bash
ROUTER_USER=admin_user
ROUTER_PASS='your password'
BASE="https://192.168.1.1"
WAN_PAGE="html/bbsp/waninfo/waninfo.asp"
PC_INTERFACE="eno1"        # default: the interface with the default route
```

The connection monitor doesn't touch the router's admin page and works with any router and ISP.

---

## Limitations

- **No per-device numbers.** ISP routers like this one only report the whole connection, so usage is split into *this PC* and *everything else*. Per-device usage needs a router that tracks it (e.g. OpenWrt or GL.iNet).
- **Runs on your PC.** While it's asleep or off, the house total is estimated from packet counts and spread evenly over those hours. The alert can't fire then.
- **One admin session.** Huawei routers usually allow one web login at a time. While you're logged in to the router page, the logger's sign-in fails and it waits 10 minutes. The dashboard shows a notice when readings stop.
- **On Linux, the router password is stored in plain text** in `router.conf` (mode 600). Anyone with access to your user account can read it. On Windows it's encrypted with DPAPI, but anything running as your Windows user can still decrypt it.
- **Self-signed certificate.** The router's HTTPS certificate isn't trusted, so the logger uses `curl -k` for the router only.
- **Known glitch:** very rarely the router reports one bogus counter value, which shows up as two minutes that together are off by exactly 4 GiB. The dashboard detects and corrects these; the terminal report doesn't yet.

## Practical tips (no scripts needed)

- **Smart TV streaming apps can drift to 4K** even when set to 1080p. Fully close the app after watching. On LG TVs, consider turning off *Quick Start+* so turning the TV off really closes apps.
- **Turn off automatic updates** for consoles, TVs and phones, or schedule them. They often run at 3–5 AM at full line speed.
- **Phones backing up while charging** can fill a 10 Mbps upload and make the internet feel broken for everyone. Cap their upload in the router's QoS settings.
- **Check the WE app at the same time every day** to see your real daily usage.

---

## Files

```
bin/internet-usage.sh             usage logger + heavy-use alert (systemd service)
bin/internet-usage-dashboard.sh   builds the dashboard data (run by the logger)
bin/internet-usage-report.sh      terminal report
bin/internet-monitor.sh           connection monitor (systemd service)
bin/set-router-login.sh           saves the router login and tests it
dashboard/index.html              the dashboard page
config/quota.conf.example         quota settings template
systemd/*.service                 unit templates (install.sh fills in the path)
install.sh                        Linux installer
windows/internet-usage.ps1        Windows usage logger + heavy-use alert
windows/internet-usage-dashboard.ps1  Windows dashboard data builder
windows/internet-monitor.ps1      Windows connection monitor
windows/set-router-login.ps1      saves the router login (encrypted) and tests it
windows/install.ps1               Windows installer (scheduled tasks) and uninstaller
```

Logs and data live in your home folder, never in the repo: `~/internet-usage.log`, `~/internet-monitor.log`, `~/internet-monitor-events.log`, `~/internet-usage-dashboard/`.

## Uninstall

```bash
systemctl --user disable --now internet-usage internet-monitor
rm ~/.config/systemd/user/internet-usage.service ~/.config/systemd/user/internet-monitor.service
rm -r ~/.config/internet-usage ~/internet-usage-dashboard   # login, quota settings, dashboard
# Logs: ~/internet-usage.log ~/internet-monitor.log ~/internet-monitor-events.log
```

## License

MIT, see [LICENSE](LICENSE).
