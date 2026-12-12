# How Duet was built: decisions and the evidence behind them

Written for whoever picks this repo up next. Each entry says what was chosen, what it beat, and what settled it.

## Capture with a muted Core Audio process tap, not a virtual driver or ScreenCaptureKit

- SuperWhisper's binary names `AudioHardwareCreateProcessTap` and `AudioHardwareCreateAggregateDevice` next to its Muffle strings (`strings` on `superwhisper.app`, version 3.6.1). Matching its mechanism means Duet's muffle behaves like the one the user already hears.
- A muted tap lets the sharing Mac delay its own copy to the shared timeline. ScreenCaptureKit can't mute the original, so the sharer would hear itself early. A HAL driver needs an installer and a coreaudiod restart.

## The tap's aggregate device holds only the tap

- The first version also listed the output device as the aggregate's clock, as Apple's sample does. With SoundSource having just switched output to AirPods, starting that aggregate while Duet also played to the AirPods stalled coreaudiod for every client (log: `IOWorkLoopInit ... Initialize failed`, then no replies). It took `sudo killall coreaudiod` to recover.
- A tap-only aggregate captured fine in every later run.

## Add Duet to SoundSource's excluded apps

- SoundSource stores exclusions in `com.rogueamoeba.soundsource` `SSAudioExclusions`; SuperWhisper's entry was already there. Writing `{bundleid, fileref: {path, pathType}}` while SoundSource is quit, then reopening it, worked: SoundSource kept the entry and filled in its own alias data.
- Capture stays blocked until this is done, because SoundSource rerouting Duet's playback into Duet's own tap would loop it.

## One shared timeline, chunk timestamps from the sharer's host clock

- Every Mac, the sharer included, plays chunk k at `stamp + clock offset + delay`. Device latency is read from the HAL (`kAudioDevicePropertyLatency` plus stream latency) and added at each Mac's own output, so different speakers still line up, with a per-device slider for what the HAL misreports (Bluetooth).
- The player corrects with a proportional speed change capped at 0.3% and seeks past 8 ms. The unit tests hold it under 0.5 ms across 48 kHz to 44.1 kHz with 150 ppm drift, and fail when the controller is disabled or the latency sign flips (checked by breaking each on purpose).

## 16-bit PCM over UDP with one chunk of redundancy

- About 1.5 Mbit/s per listener, under the 1280-byte Tailscale MTU per packet. No codec delay and no CPU to speak of. Opus would cut bandwidth but add 20+ ms and a dependency; on a LAN or AWDL link that trade wasn't worth it.

## Discovery: Bonjour with peer-to-peer Wi-Fi, plus the local tailscale CLI

- `includePeerToPeer` lets two Macs find each other over AWDL even when campus Wi-Fi isolates clients. Tailscale doesn't carry Bonjour, so Duet asks `tailscale status --json` for online Macs every 20 s and says hello on port 47474.

## Pairing: X25519, commit-then-reveal, four digits

- The Opus review showed a 4-digit code alone is grindable by a man in the middle. The initiator now sends a hash of its key first and reveals it only after seeing the other key.
- Every later message carries an HMAC and a signed wall-clock stamp; stale or repeated ones are dropped. Audio isn't encrypted (it is music on a LAN); that is the open item if this ever carries anything private.

## Muffle trigger: the dictation app's microphone flag

- `kAudioProcessPropertyIsRunningInput` on SuperWhisper's process object changes the moment it opens the mic and costs nothing while idle. Verified idle-state reading on this Mac; a live SuperWhisper dictation was not triggered during the build.

## What two reviews changed

Astra (real-time core) and Opus (app and security) reviewed independently. Fixed: two sender threads possible, stale chunks crossing a capture restart, a failed output leaving a muted tap with no playback, cross-queue races on device readings, self-exclusion failing open, solo-muffle delay computed before the output started, negative-frame cache aliasing, replayable signed messages, unauthenticated hellos reviving friends, the grindable pairing code, state-file migration.
