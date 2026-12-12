# Duet

Duet is a menu bar app for two or more Macs in the same room. It does two things.

1. **Play together.** One Mac shares whatever it is playing. Every paired Mac that has "Listen along" on plays the same audio at the same instant, the sharing Mac included. On two local test nodes the playback instants agree within 0.04 ms.
2. **Muffle together.** When someone starts dictating with SuperWhisper (or MacWhisper), music playing on the other Macs' speakers gets the same softened, low-passed "muffle" SuperWhisper applies locally. It comes back when they stop talking.

Built by Claude Opus 5.5 (the `opus-` in the repo name). The app is about 600 KB zipped and idles at no CPU: it only taps audio while sharing, listening, or muffling.

<p>
<img src="docs/images/pair.png" width="260" alt="Pairing with a four-digit code">
<img src="docs/images/sharing.png" width="260" alt="Sharing this Mac's audio in sync">
<img src="docs/images/muffled.png" width="260" alt="Muffled while a friend dictates">
</p>

## Install

On each Mac:

```bash
curl -fsSL https://raw.githubusercontent.com/SamGu-NRX/opus-duet/main/install.sh | bash
```

That downloads the latest release into `/Applications/Duet.app` and opens it. Or grab `Duet.zip` from [Releases](https://github.com/SamGu-NRX/opus-duet/releases), unzip it, and move Duet to Applications.

Needs macOS 15 or later.

## First launch

macOS asks a few things once:

- **Local network.** Allow, so Duet can find the other Mac.
- **Incoming connections** (only if the firewall is on). Allow.
- **System audio recording**, the first time you share or something gets muffled. Allow. Duet only listens live; nothing is saved.
- **SoundSource.** If SoundSource is running, Duet shows a "Set up SoundSource" card. Click Set Up. It adds Duet to SoundSource's Excluded Applications and restarts SoundSource once, the same thing SuperWhisper's Muffle setup does. Without it SoundSource would reroute Duet's own playback back into Duet.

If your menu bar is full or managed by Ice or Bartender, open Duet again from Applications and its window appears under the menu bar.

## Pairing

Open Duet on both Macs. Each Mac lists the other under People within a couple of seconds.

- Click **Pair** next to your friend's Mac. Both Macs show the same four digits. If they match, you click **Codes Match** and your friend clicks **Pair**.
- Pairing works without shared Wi-Fi: Duet also looks over peer-to-peer Wi-Fi (the link AirDrop uses), which helps on campus networks that block devices from seeing each other.
- Over Tailscale, Macs on the same tailnet find each other automatically. You can also type a name or address under ••• › Connect by Address.

Pair once. After that the Macs reconnect on their own.

## Use

- **Share this Mac's audio.** Click the big card. Everyone with Listen along on starts playing your audio in sync. Click again to stop. If someone else starts sharing, they take over.
- **Listen along.** On by default. Turn it off to keep your Mac quiet while others share.
- **Muffle together.** On by default. While a friend dictates, music on your speakers softens. It skips headphones and AirPods, since they don't leak into anyone's microphone. It works whether or not you're sharing.
- **Sound on (device) › Timing.** If one Mac sounds early, slide its timing right. Bluetooth speakers like an Echo Dot usually need +100 to +250 ms. Duet remembers the setting per output device.

## How it works

- **Capture.** A Core Audio process tap records everything the Mac plays except Duet itself and the dictation apps, and mutes it at the speakers. Duet then plays it back on the shared timeline, so the sharing Mac hears the same delayed copy as everyone else. This is the same mechanism SuperWhisper's Muffle uses.
- **Timeline.** Audio moves in 128-frame chunks (2.7 ms), each stamped with the sharer's host clock. Every Mac plays a chunk at `stamp + clock offset + playout delay`, measured at its own speaker using the device's reported latency. The playout delay is the slowest participant's output lead plus a network margin, about 100 ms on a local network. It grows if a listener reports late chunks.
- **Clocks.** Peers exchange NTP-style pings four times a second. The estimate follows the fastest recent round trip, because it has the least room for queueing to skew it.
- **Staying locked.** A listener's player measures its timing error every callback and nudges its resampling ratio by up to 0.3% to close it. Errors past 20 ms seek with a 64-frame crossfade. This absorbs sample-rate differences (48 kHz to 44.1 kHz) and crystal drift.
- **Network.** UDP via Network.framework, with Bonjour discovery over Wi-Fi, peer-to-peer Wi-Fi and Tailscale. 16-bit PCM, about 1.5 Mbit/s per listener, with each packet also carrying the previous chunk so one lost packet loses nothing. Silent chunks send no audio bytes.
- **Pairing and trust.** X25519 key agreement, a four-digit comparison code derived from the shared key, and an HMAC-SHA256 tag on every later message. Unpaired devices can't make a Mac play or muffle.
- **Muffle.** Duet watches SuperWhisper's microphone state through Core Audio's per-process input flag, which notifies within milliseconds and costs nothing while idle. The change goes to friends three times in 120 ms. Their player sweeps a 4th-order low-pass from 20 kHz down to 650 Hz and drops 7 dB, over about 100 ms in and 300 ms out.

## Measured

All on one MacBook Pro (macOS 26.6) with two Duet nodes as separate processes over UDP, playing to a silent virtual device. A third process tapped both nodes' output and compared click onsets on the host clock. `scripts/verify-sync.sh <virtual-device-uid>` reruns it.

| Check | Result |
| --- | --- |
| Playback offset between host and listener, 31 s clock skew, 1% packets dropped | median 0.000 ms, worst 0.021 ms over 12 clicks |
| Same with 42 s skew and 2% dropped | median 0.024 ms, worst 0.045 ms |
| Muffle reaching the sharing Mac after a listener starts dictating | under 100 ms |
| 10% of audio packets dropped on purpose | 2 to 4 lost chunks a second (each 2.7 ms) |
| The installed app, muffling while a friend's node dictates | replays this Mac's audio through the filter, then releases the tap |
| Unit tests: sync across 48 kHz to 44.1 kHz with 150 ppm drift, muffle depth, message auth and replay stamps | 9 pass |

Not yet measured: two physical Macs in one room, acoustic sync through Bluetooth speakers (that is what the Timing slider is for), and SuperWhisper's own dictation toggling Duet live. Duet reads SuperWhisper's microphone state the same way it read the test node's simulated dictation, but I didn't start a real dictation at 4 a.m. next to a sleeping owner.

## Build

```bash
swift test
scripts/build-app.sh            # dist/Duet.app and dist/Duet.zip, ad hoc signed
DUET_SIGN_IDENTITY=<cert SHA-1> scripts/build-app.sh
```

`duetctl` is the test harness: `node` runs a headless Duet node, `record` measures playback sync between processes, `play` plays a file to a chosen device, `devices` and `procs` list audio devices and active audio processes.
