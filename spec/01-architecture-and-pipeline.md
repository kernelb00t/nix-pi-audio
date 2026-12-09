# Specification 01: Audio Pipeline & DSP Architecture

## 1. Pipeline Overview

All audio sources (Spotify Soloist, AirPlay 2 via Shairport-Sync, and Bluetooth via BlueZ) stream stereo PCM audio (44.1 kHz / 48 kHz, 16/24-bit) into a **system-wide PipeWire daemon** (`services.pipewire.systemWide = true`).

```mermaid
flowchart TD
    subgraph Clients["Audio Sources"]
        S["Spotify Soloist"]
        A["Shairport-Sync (AirPlay 2)"]
        B["BlueZ (Bluetooth A2DP)"]
    end

    subgraph PipeWire["PipeWire Server (System-Wide)"]
        P_ALSA["PipeWire ALSA Module (/run/pipewire)"]
        
        subgraph DSP["DSP Filter-Chain (Optional)"]
            EQ_IN["effect_input.eq (Default Virtual Sink)"]
            BQ1["Biquad Filter 1 (bq_peaking)"]
            BQ2["Biquad Filter 2 (bq_highshelf)"]
            EQ_OUT["effect_output.eq"]
            EQ_IN --> BQ1 --> BQ2 --> EQ_OUT
        end

        PW_SINK["ALSA Physical Output Node (WirePlumber Route: 100%)"]
    end

    subgraph Hardware["Audio Hardware"]
        SINK_JACK["Onboard Jack (bcm2835)"]
        SINK_AMP2["HiFiBerry Amp2 (I2S DAC)"]
        SINK_DIGI["HiFiBerry Digi (S/PDIF Optical/Coax)"]
    end

    Clients --> P_ALSA
    P_ALSA -->|"If EQ is enabled"| EQ_IN
    P_ALSA -->|"If EQ is disabled"| PW_SINK
    EQ_OUT --> PW_SINK

    PW_SINK --> SINK_JACK
    PW_SINK --> SINK_AMP2
    PW_SINK --> SINK_DIGI
```

---

## 2. PipeWire & WirePlumber Configuration

### 2.1 System-Wide Mode (`systemWide = true`)
- PipeWire runs under the `pipewire` system user with no desktop login session.
- Runtime directory is `/run/pipewire`.
- Client access is granted through the `pipewire` system group and unix domain sockets.
- Audio clients (Soloist, Shairport-Sync, BlueZ) feed audio via `libasound_module_pcm_pipewire.so`.

### 2.2 WirePlumber Routing & 100% Default Volume
- **Hardware Sink Volume at 100%:**  
  By default, WirePlumber initializes physical ALSA sinks at 40% volume (-24 dB). To preserve dynamic range and let application clients (or the Onkyo receiver) control listening volume, WirePlumber is explicitly configured with:
  ```nix
  wireplumber.extraConfig."50-default-volume"."wireplumber.settings" = {
    "device.routes.default-sink-volume" = 1.0;
  };
  ```
- **Embedded Optimization (Camera Probing Disabled):**  
  WirePlumber by default probes V4L2 and `libcamera` devices, producing `DmaBufAllocator` errors and delaying startup on headless audio boards. Camera capture is disabled:
  ```nix
  wireplumber.extraConfig."10-disable-camera"."wireplumber.profiles" = {
    main = { "hardware.video-capture" = "disabled"; };
  };
  ```

### 2.3 Restarting PipeWire
Soloist and shairport-sync do not reconnect to PipeWire on their own: after `systemctl restart pipewire wireplumber` on 2026-12-09, shairport-sync logged `stream disconnected unexpectedly -- will reconnect on next configure()` and Soloist stayed `playing` with no sound, until both were restarted by hand. `soloist.service` and `shairport-sync.service` are therefore `PartOf` `pipewire.service` (in addition to their existing `Wants`/`After` on it):
- A stop or restart of `pipewire.service` (by hand, or by `switch-to-configuration` when its unit changes) also stops or restarts them; `nqptp` follows shairport-sync (its own `PartOf`, spec 02 section 1.2). A unit that was not running is not started. The current Spotify or AirPlay session is cut for a few seconds and the sender has to resume it.
- `PartOf`, not `BindsTo`: starting PipeWire again after a plain `systemctl stop pipewire` does not restart them (`systemctl start soloist shairport-sync` or a reboot does).
- WirePlumber is not part of it: `wireplumber.service` is already `BindsTo` `pipewire.service` (upstream unit), so a PipeWire restart restarts it too. A restart of WirePlumber alone leaves the client streams connected to PipeWire, and WirePlumber links them again when it starts, so the sources do not need restarting.
- Bluetooth needs nothing: the A2DP nodes belong to PipeWire/WirePlumber themselves (BlueZ monitor) and are recreated with them.
- The audio arbiter reconnects to the Soloist WebSocket by itself (retry every 3 s), so it needs no restart either.

---

## 3. Parametric DSP Equalizer (`hosts/equalizer.nix`)

### 3.1 Filter-Chain Architecture
The equalizer is implemented using PipeWire's built-in `libpipewire-module-filter-chain`.
- **Input Node Name:** `effect_input.eq` (registered as an audio sink for incoming streams).
- **Output Node Name:** `effect_output.eq` (connected to the physical ALSA playback sink).
- **Stereo Processing & Port Names:**  
  PipeWire biquad filter nodes (`bq_peaking`, `bq_highshelf`, `bq_lowshelf`) are mono primitives with a single input port `In` and a single output port `Out`.  
  To process stereo signals without channel imbalances or `unknown output port` errors, the filter chain specifies:
  ```text
  audio.channels = 2
  audio.position = [ "FL" "FR" ]
  ```
  PipeWire automatically clones the mono filter graph across both left and right audio channels.

### 3.2 Routing Priority
To ensure incoming audio automatically routes through the equalizer rather than bypassing directly to the raw ALSA sink, the priority of `effect_input.eq` is raised:
```text
priority.driver = 2000
priority.session = 2000
```

### 3.3 Gain Structure & Headroom (Preamp)
Applying positive gain (boost) requires a negative global preamplification gain (**Preamp**) to prevent digital clipping (exceeding 0 dBFS).  
For example, in `hosts/devices/chambre-de-leo.nix` (Moode Audio *Lo Boost* migration):
- `preamp` = -4.80 dB
- Band 1: 31 Hz, Q = 1.41, Gain = +12.24 dB (relative to flat reference)
- Band 2: 63 Hz, Q = 1.41, Gain = +4.32 dB

### 3.4 Left/Right Swap (`settings.swapChannels`)
When a device sets `swapChannels = true` (default `false`, `hosts/settings.nix`), the playback stream of the filter-chain (`effect_output.eq`) declares its channels as `audio.position = [ "FR" "FL" ]`, overriding the global `[ "FL" "FR" ]` for that stream only. The processed left channel is therefore linked to the right port of the sound card and vice versa. Every source (Soloist, AirPlay, Bluetooth) goes through the equalizer, so all of them are swapped. The swap needs the equalizer (`equalizer.enable = true`): an assertion rejects `swapChannels` without it. No device enables it at the moment (chambre-de-leo did until its speakers were rewired).

NixOS does not restart PipeWire when its configuration files change (the `pipewire.service` unit stays the same): after an upgrade that changes the filter-chain, the new settings apply at the next reboot or after `systemctl restart pipewire` (WirePlumber, Soloist and shairport-sync are restarted with it, section 2.3).
