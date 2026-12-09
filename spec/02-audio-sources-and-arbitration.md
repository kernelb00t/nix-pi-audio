# Specification 02: Audio Sources & Arbitration

## 1. Audio Sources

The system runs three independent audio receiver daemons:

### 1.1 Spotify Connect (Soloist) — [`hosts/soloist.nix`](../hosts/soloist.nix)
- **Binary:** Official proprietary Spotify Soloist daemon for ARM64 (`aarch64-linux`), which updates itself in place.
- **Authentication:** Requires a Spotify Soloist API key (`SOLOIST_API_KEY`) supplied in `soloist.env`.
- **RAM Cache (tmpfs):** To protect the SD card from flash wear caused by continuous streaming, Soloist's playback cache is stored in a dedicated `tmpfs` mounted at `/var/cache/soloist`:
  - Size: `cacheRamPercent` (30% of total system RAM, ~1.2 GB on a 4 GB Pi 4).
  - Maximum allocation: `cacheFillPercent` (85% of that tmpfs).
- **PipeWire restart:** `soloist.service` is `PartOf` `pipewire.service`: Soloist does not reconnect to a restarted PipeWire by itself (spec 01 section 2.3).
- **Telemetry & WebSocket API:** Soloist provides a local unauthenticated WebSocket server at `127.0.0.1:8765`. Real-time `playback_changed` events publish current playback states (`playing`, `paused`, `buffering`, `idle`).

### 1.2 AirPlay 2 (Shairport-Sync) — [`hosts/airplay.nix`](../hosts/airplay.nix)
- **Binary:** `shairport-sync` compiled with AirPlay 2 support (PipeWire audio backend, ALAC/AAC hardware/software decryption).
- **PTP Clock Synchronization:** Coupled with `nqptp` (listening on UDP ports 319 and 320) for multi-room sub-millisecond clock synchronization. `nqptp` is `PartOf` `shairport-sync.service`: every stop or restart of shairport-sync (upgrade, arbiter takeover) also restarts `nqptp`, so a stuck clock daemon cannot leave AirPlay connected but silent (observed on 2026-11-24 after eight months of `nqptp` uptime). Conversely, `shairport-sync.service` has the `nqptp` unit in its `restartTriggers`: an upgrade that changes `nqptp` restarts both, because shairport-sync keeps reading the old clock from shared memory when `nqptp` is restarted alone (AirPlay silent after the 2026-11-25 automatic upgrade). The generated `/etc/shairport-sync.conf` is in the same `restartTriggers`: the NixOS module does not restart shairport-sync when its configuration changes (the old settings kept running after the 2026-11-30 upgrade). `shairport-sync.service` is also `PartOf` `pipewire.service`: it does not reconnect to a restarted PipeWire by itself (spec 01 section 2.3).
- **mDNS Announcement:** Broadcasted across the local network via Avahi using the configured device display name (`settings.deviceName`).
- **Activity State Hooks (the AirPlay "playing" state):** AirPlay counts as playing on real audio activity, like Spotify (`playing`/`paused`) and Bluetooth (transport `active`), not for the whole session. shairport-sync's *active state* follows the sender's play/pause: in AirPlay 2, `SETRATEANCHORI` with rate 1 (play, resume) signals activity, rate 0 (pause) and the end of a session signal inactivity. The marker follows that state:
  - `run_this_before_entering_active_state`: creates marker file `/run/audio-arbiter/airplay`.
  - `run_this_after_exiting_active_state`: deletes it, `active_state_timeout` (2 s) after the last activity (pause or end of play).
  - The 2 s absorb the short inactive blip shairport-sync signals between the buffered-stream `SETUP` and the first `SETRATEANCHORI` (the hooks run without waiting, so a 0 s timeout could reorder a `touch` and an `rm`). A pause therefore releases `busy` after about 2 s; the Shelly plug then waits `OFF_DELAY` (20 s), so a pause shorter than about 20 s never switches the speakers off, and resuming recreates the marker.
  - The play begin/end hooks (`run_this_before_play_begins`, `run_this_after_play_ends`) are no longer used: they span the whole session, pauses included.
  - A client that disappears without pausing (phone leaving the Wi-Fi) leaves shairport-sync in the active state, rendering silence: that case is handled by the arbiter (section 3.4).
- **Session timeout:** `sessioncontrol.session_timeout = 60` (set explicitly; it is also the shairport-sync 5.x default). It applies to AirPlay 2 as well: it is the TCP keepalive of the RTSP connection (idle `timeout - 25` s, then 5 probes 5 s apart), and when the keepalive fails the session ends (then the active state ends 2 s later). shairport-sync rejects any value below 60 (warning, default used), so it cannot provide a faster release; the arbiter does that (section 3.4).

### 1.3 Bluetooth Audio (BlueZ A2DP) — [`hosts/bluetooth.nix`](../hosts/bluetooth.nix)
- **Bluetooth Stack:** BlueZ 5 running in A2DP Sink mode.
- **Audio Codecs:** High-bitrate SBC and SBC-XQ.
- **Bluetooth Agent:** Automatic background `bt-agent` accepting pairing requests without PIN codes.
- **Device Broadcast Name:** Advertised on Bluetooth as `<settings.deviceName> BT`.
- **Playback Detection:** Monitors D-Bus (`org.bluez`) for connected `org.bluez.Device1` objects (each one a source) and, per device, an active `org.bluez.MediaTransport1` (`State == "active"`) meaning it is playing.

---

## 2. Audio Arbiter Daemon (`audio-arbiter.service`)

The Python daemon [`hosts/arbiter.py`](../hosts/arbiter.py) runs continuously to enforce mutual exclusivity: **the most recently started playback source wins**.

```mermaid
sequenceDiagram
    autonumber
    actor User as User
    participant Spotify as Soloist (Spotify)
    participant Arbiter as Audio Arbiter
    participant AirPlay as Shairport-Sync (AirPlay 2)
    participant BT as BlueZ (Bluetooth)
    participant Shelly as Shelly Plug (HTTP)

    Note over Spotify,BT: AirPlay 2 is currently streaming
    User->>Spotify: Starts playback on Spotify Connect
    Spotify-->>Arbiter: WebSocket: playback_changed (playing)
    Arbiter->>Arbiter: Debounce timer MIN_PLAY (4s)
    Note over Arbiter: Spotify still playing after 4s? YES
    Arbiter->>AirPlay: systemctl restart shairport-sync.service (KICK)
    AirPlay-->>User: iPhone/Mac UI immediately shows disconnected
    Arbiter->>Shelly: Switch speaker power ON (if off)
    Arbiter->>Arbiter: Writes '1' to /run/audio-arbiter/busy
```

---

## 3. Arbitration Rules & Timing Parameters

| Parameter | Default Value | Purpose |
|:---|:---|:---|
| `MIN_PLAY` | `4.0 s` | Minimum duration a source must sustain uninterrupted playback before kicking other sources. Prevents accidental disconnects from track browsing, incoming notifications, or connection handshakes. |
| `LOCKOUT` | `15.0 s` | Immunity window preventing a recently disconnected source from immediately re-interrupting the new source. |
| `OFF_DELAY` | `20.0 s` | Silence duration required before switching off the Shelly speaker plug (`settings.shellyOffDelaySec`). Counted from the moment no source plays any more: for AirPlay, when the marker is removed (about 2 s after a pause or the end of play, or when the arbiter ends a lost session, section 3.4). Not changed by the AirPlay rules. |
| `AIRPLAY_LOST_AFTER` | `15.0 s` | An AirPlay client that sent nothing on its RTSP connection for this long and does not answer ping is considered gone: the session is ended (section 3.4). |
| `VOLUME_GUARD` | `10.0 s` | Window after Soloist becomes the active Spotify Connect device during which a volume jump is corrected. |
| `VOLUME_JUMP` | `90` | Volume (0-100) reported inside that window that counts as a jump. |
| `START_VOLUME` | `30` | Fallback volume when no earlier level is known (or it was itself a jump). |
| `STATE_DIR` | `/run/audio-arbiter` | In-memory `tmpfs` directory for IPC state files. |

### 3.0 Spotify volume on activation
Spotify sometimes pushes volume 100 to Soloist a few seconds after it becomes the active device, while the app still shows the previous level, so playback starts too loud. The arbiter follows `is_active` and `volume` on the Soloist WebSocket. Within `VOLUME_GUARD` of an inactive-to-active transition, a volume of at least `VOLUME_JUMP` is set back once (`{"type":"command","command":"set_volume","volume":N}`) to the last volume seen outside that window, or `START_VOLUME`. Any later change from the app is left alone.

### 3.1 Kick (Disconnect) Mechanism
To ensure streaming applications visibly reflect the handover on phones and laptops, competing sources are disconnected rather than merely muted:
- **Spotify:** Restarts `soloist.service` via `systemctl restart`. The Spotify app immediately drops back to local playback.
- **AirPlay 2:** Removes `/run/audio-arbiter/airplay` and restarts `shairport-sync.service`. iOS/macOS Control Center releases the route. This also applies when AirPlay is not playing but a client still holds a session (paused or idle): the arbiter checks for an established RTSP connection on TCP port 7000 (`/proc/net/tcp`, `/proc/net/tcp6`), otherwise the phone stays connected while another source plays.
- **Bluetooth:** see section 3.3.

### 3.3 Bluetooth: every device is a source
- The arbiter tracks **all** connected BlueZ devices (`org.bluez.Device1` with `Connected == true`). Each one is a distinct source keyed `bt:<D-Bus object path>`; it counts as *playing* only while its `org.bluez.MediaTransport1` is `active`. A device that is connected but idle never makes the system busy (`busy` stays `0`, the Shelly plug is not held on).
- When any source wins (after the usual `MIN_PLAY` confirmation), **every connected Bluetooth device other than the winner is disconnected**, playing or not (`devices_to_disconnect(winner, connected_devices)`). If the winner is a Bluetooth device it is the only one left connected: one phone at a time, the last one to play wins.
- Clean disconnect: if the device exposes an AVRCP player (`org.bluez.MediaPlayer1` under its path), `Pause` is sent first (errors ignored), the arbiter waits `BT_PAUSE_WAIT` (0.3 s), then calls `Device1.Disconnect`. Each disconnection is logged (`disconnected <device> (pause sent | no player)`). An error on one device does not prevent the others from being handled.
- No kick loop: a disconnected device gets a `LOCKOUT` (15 s) that survives its disconnection, so when it reconnects by itself (an iPhone does so after about 40 s) a short "playing" blip cannot win; it must play for `MIN_PLAY` (4 s) like any other source.

### 3.4 AirPlay client lost (phone leaves the Wi-Fi)
When the phone leaves the network during an AirPlay session (out of range, Wi-Fi switched off), it never closes the RTSP connection. Left alone, shairport-sync only notices through its RTSP keepalive (`session_timeout`, 60 s minimum): until then the marker stays, `busy` stays `1` and the Shelly plug stays on. The arbiter ends such a session after about `AIRPLAY_LOST_AFTER` (15 s):
- Every second, for each established connection on TCP port 7000 it reads the time since data was last received (`ss -tin`, field `lastrcv`; pure ACKs and keepalive replies do not reset it). A connected iOS/macOS client sends data on that connection about every second while a stream is set up (`POST /feedback` and other requests; measured on 2026-11-30: `lastrcv` never above ~1.3 s while playing).
- When `lastrcv` reaches `AIRPLAY_LOST_AFTER - AIRPLAY_PING_WAIT` (`AIRPLAY_PING_WAIT` = 3 s), the arbiter pings the client's address (`ping -c 3 -i 0.5 -w 3`). Any reply: the client is still on the network (for example a quiet paused session), nothing is done and that client is not pinged again for `AIRPLAY_LOST_AFTER`. No reply: the client is gone.
- Gone: same action as a kick (section 3.1), logged `airplay: client <address> silent for N s and unreachable, ending the session`: `/run/audio-arbiter/airplay` is removed and `shairport-sync.service` is restarted (which also restarts `nqptp`).
- This applies whether the session is playing or paused. A short Wi-Fi blackout (roaming, a few seconds) does not end the session: traffic resumes before the threshold.

Expected sequence when the phone leaves during playback: the phone disappears (t = 0; shairport-sync keeps rendering silence, the marker stays) → session ended and marker removed by the arbiter at about 15 s → `busy` = `0` → the Shelly plug is switched off `OFF_DELAY` later, about 35 s in total (instead of about 60 s + 2 s + 20 s with shairport-sync's keepalive alone). The phone coming back within those 15 s resumes normally.

### 3.2 IPC State Contract
- `/run/audio-arbiter/busy`: Contains `1\n` if any source is actively playing (`any(playing.values())`), or `0\n` when idle. Connected but idle Bluetooth devices do not count. Read by [`hosts/onkyo-bridge.py`](../hosts/onkyo-bridge.py) for zero-latency audio detection.
- `/run/audio-arbiter/airplay`: Present only while AirPlay is in shairport-sync's active state (playing; removed about 2 s after a pause or the end of play, or by the arbiter when it ends a session).
