# outage-proof-livestream

A church livestream that keeps going when the internet drops.

OBS records the service to a `.ts` file on the church PC and never touches the network. A small Windows service reads that file while it grows and sends it to a relay on a VPS, which feeds one to four YouTube channels.

The relay confirms every byte once it is on its own disk. Only confirmed bytes count as sent. After an outage of the network, the router or the relay, the relay says how much it has and the PC continues from there, faster than the recording grows. The file on the church PC is the buffer, so nothing you recorded is skipped or reordered.

YouTube plays about four minutes behind. While those four minutes last, viewers do not notice an outage. If it lasts longer, YouTube freezes and then continues from where it stopped.

## Status

The confirmed transport is new. In our test with real 4K video, a 30-second outage and a 40-second buffer, 2250 of 2250 frames came through and the longest pause was 0.7 seconds. It has not carried a real service yet. The older `tcp` transport has carried ours.

## How it fits together

```
church PC                                              VPS
OBS -> recording.ts -> pusher.ps1 == ssh tunnel ==> receiver -> file on disk -> reader -> YouTube
                                  <== confirmed ===                            (one per channel, 4 min behind)
```

## Requirements

- **Church PC:** Windows 10 or newer, PowerShell 7.4+, ffmpeg 7.1.x on `PATH`
- **Relay:** an Ubuntu VPS with a public IP (no bonded WAN, no special router, no tunnel required)

## Setup: the church PC

1. Clone this repository onto the machine that runs OBS.
2. Make an ssh key without a passphrase for the tunnel. The VPS setup needs the `.pub` file.
   ```powershell
   ssh-keygen -t ed25519 -f relay-key
   ```
3. Copy `.env.example` to `.env` and set these lines:

   | Line | Value |
   |---|---|
   | `RECORDING_FOLDER_PATH` | the folder OBS records `.ts` files into |
   | `RELAY_PROTOCOL` | `confirmed` |
   | `RELAY_HOST` | `127.0.0.1`, because the tunnel ends on this PC |
   | `RELAY_PORT`, `TUNNEL_LOCAL_PORT` | the same free port on this PC |
   | `TUNNEL_VPS_HOST`, `TUNNEL_VPS_PORT`, `TUNNEL_VPS_USER` | the address, ssh port and tunnel user of your VPS |
   | `TUNNEL_REMOTE_PORT` | the relay's port on the VPS, `8891` unless you changed it |
   | `TUNNEL_SSH_IDENTITY_FILE` | the full path of `relay-key` |
   | `TUNNEL_INTERFACE_ALIAS` | the network adapter the stream may use, as shown by `Get-NetAdapter` |

4. Set up the VPS (next section).
5. From an elevated PowerShell, register the service and the tunnel:
   ```powershell
   .\install.ps1
   .\install.ps1 -RegisterTunnel
   ```
6. Open `http://localhost:8787`, start recording in OBS and press Start. YouTube begins when the relay holds four minutes of video.

If `.env` does not exist, `install.ps1` makes one with `RELAY_PROTOCOL=confirmed`. It never changes an existing `.env`. An older install without that line stays on `tcp`. Update its relay first, then add the line, because the PC and the relay must use the same transport.

`install.ps1` registers a Windows Scheduled Task (`GaplessSupervisor`) that starts the supervisor at boot. The task runs `supervisor.ps1` as the account that ran the elevated installer (or the one passed as `-OperatorUserName`) under S4U, so it runs at boot before anyone logs on and stores no password. It has a boot trigger, a daily 04:05 watchdog and no execution time limit. The daily watchdog repeats every 5 minutes, so a supervisor that died is relaunched within 5 minutes, and a running one is never touched. A legacy `GaplessSrtPusher` task from older installs is removed automatically. The supervisor comes up **idle** and streams nothing until an operator explicitly presses Start on the dashboard.

## Setup: the VPS, confirmed transport

You need Debian 12 or newer, or Ubuntu 22.04 or newer. HEVC video needs ffmpeg 6.1 or newer on the VPS, which is newer than those two ship. H.264 works with their own version.

1. On the recording PC, create a key for the tunnel:
   ```powershell
   ssh-keygen -t ed25519 -f relay_ed25519
   ```
2. Copy the whole `tools/` folder to the VPS. The scripts must keep their Linux line endings.
3. On the VPS, as root, preview the changes and then install:
   ```bash
   export TUNNEL_PUBLIC_KEY="ssh-ed25519 AAAA... the content of relay_ed25519.pub"
   export YOUTUBE_CHANNELS="main"
   DRYRUN=1 bash tools/vps/setup-confirmed-relay.sh
   bash tools/vps/setup-confirmed-relay.sh
   ```
   `YOUTUBE_CHANNELS` takes one to four names, for example `"main spanish"`.
4. Put your YouTube address and stream key into `/etc/smooth-relay/env`, one line per channel, for example `YT_RTMPS_URL_MAIN=rtmps://a.rtmp.youtube.com/live2/YOUR-STREAM-KEY`. Then run the setup script again.
5. On the PC, set the `TUNNEL_*` lines in `.env`: user `relay-tunnel`, remote port `8891`. Then run `install.ps1 -RegisterTunnel`.

The relay listens only on the VPS itself, so do not open a port for it. The tunnel user can do nothing except reach the relay.

## Setup: the VPS, older transports (tcp and srt)

1. Copy the `tools/vps/` folder to the VPS.
2. Run it once with `DRYRUN=1` to preview what it would do, with zero side effects:
   ```bash
   DRYRUN=1 bash tools/vps/setup-vps.sh
   ```
3. Run it for real:
   ```bash
   bash tools/vps/setup-vps.sh
   ```
   This installs ffmpeg if missing, creates a chmod-600 env file at `/etc/default/outage-proof-relay` (empty — you must fill it in yourself), and installs + starts a systemd relay unit listening on port `8890` (the default; override with `RELAY_PORT=...`).
4. Add your YouTube ingest URL to the env file it created:
   ```bash
   echo 'YT_URL=rtmps://a.rtmp.youtube.com/live2/YOUR-STREAM-KEY' | sudo tee -a /etc/default/outage-proof-relay
   sudo systemctl restart outage-proof-relay.service
   ```
5. Open the relay port (`8890` by default) in the VPS firewall — TCP for the default transport, UDP if you chose SRT.

Re-running `setup-vps.sh` is safe at any time, including while a stream is live: it only restarts the relay unit when its configuration actually changed. `DRYRUN=1` mutates nothing at all — not the filesystem, not systemd.

## Transports

`RELAY_PROTOCOL` in `.env` picks one. Both ends must use the same.

| Transport | Status | Notes |
|-----------|--------|-------|
| `confirmed` | For new installs | The relay confirms every stored byte. Runs through an ssh tunnel, so the relay port is not open to the internet. |
| `tcp` | Older | ffmpeg pushes over plain TCP. It cannot tell what reached the relay. |
| `srt` | Older, advanced | Rides UDP and needs a libsrt-enabled ffmpeg on both ends, with `transtype=file` on both. A mismatch is rejected with `REJECT 1012 MessageAPI/StreamAPI collision`. On an uncontrolled path its retransmissions can add load, cause more loss and so more retransmissions. |

With `tcp` and `srt` the dashboard says that delivery is not confirmed, and Skip to live and Stop now are off.

Your upload has to be clearly faster than the recording. Catching up takes about outage x recording speed / (upload - recording speed). With a 26 Mbit/s recording and a 40 Mbit/s upload, a 3-minute outage needs about 6 minutes.

## Dashboard

The supervisor serves it at `http://localhost:8787`, on this PC only. It is plain HTML and JavaScript with no build step.

The top line says what is happening: YouTube is OK, the internet is down, catching up, YouTube has probably frozen, one channel is down, the VPS can't be checked, the buffer is filling, or finished. The bar below shows how much video is safe on the relay and how much is only on this PC. During an outage the first number counts down to the moment viewers notice.

Nothing on the page is green unless the relay has confirmed something in the last 3 seconds.

| Button | What it does | What viewers miss |
|---|---|---|
| Start | Sends the current recording. | nothing |
| Finish | Sends the rest, lets YouTube play it all, then stops. | nothing |
| Skip to live | Drops what is not sent yet and continues from now. | the unsent part |
| Stop now | Ends YouTube within seconds. OBS keeps recording. | everything still buffered |

Each button shows its cost before you press it, and all but Start ask first. The speed graph shows confirmed upload against the recording for the last 10 minutes, with interruptions striped.

Under More you find the upload limit, the recordings, the settings and technical details. Buttons to reconnect a single YouTube channel appear there only for the channels listed in `lib/SmoothRelayUnits.psm1`, and only when the `PROBE_VPS_SSH_*` lines in `.env` give this PC admin access to the VPS.

To look at the page without a stream, run `pwsh -File tests/Show-DashboardFixture.ps1 -Fixture network-down`. It shows made-up data.

## Scope, honestly

This is church-tech tooling extracted from one production deployment, not a polished product. It assumes a specific workflow (OBS records to disk, a pusher tails that file, a VPS relay fans out to YouTube) and it has sharp edges. Read the code before you trust it with a service you can't afford to lose.

## License

Licensed under the [GNU Affero General Public License v3.0](./LICENSE) (AGPL-3.0).
