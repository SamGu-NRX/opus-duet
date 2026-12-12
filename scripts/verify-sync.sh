#!/bin/bash
# Silent end-to-end check on one Mac: two Duet nodes pair, one shares a click track, a third process
# records both nodes' playback and prints how far apart the clicks landed. Everything plays to a
# virtual output device, so nothing is audible. Usage: scripts/verify-sync.sh <virtual-device-uid>
set -euo pipefail
cd "$(dirname "$0")/.."
DEVICE="${1:?pass a virtual output device UID; list them with: .build/debug/duetctl devices}"
swift build --product duetctl >/dev/null
B=.build/debug/duetctl
work=$(mktemp -d)
python3 -I - "$work/clicks.wav" <<'PY'
import math, struct, sys, wave
rate = 48000
w = wave.open(sys.argv[1], "wb"); w.setnchannels(2); w.setsampwidth(2); w.setframerate(rate)
frames = bytearray()
for i in range(rate * 10):
    t = i % (rate // 2)
    v = int(0.8 * math.sin(2 * math.pi * 3000 * t / rate) * 32767) if t < rate * 0.002 else 0
    frames += struct.pack("<hh", v, v)
w.writeframes(bytes(frames)); w.close()
PY
"$B" play --file "$work/clicks.wav" --device "$DEVICE" --seconds 20 >/dev/null 2>&1 & source_pid=$!
"$B" node --name listener --store "$work/b.json" --port 47202 --auto-accept --device "$DEVICE" --skew-ms 31415.9 --seconds 14 >"$work/b.log" 2>&1 & listener=$!
sleep 0.5
"$B" node --name host --store "$work/a.json" --port 47201 --connect 127.0.0.1:47202 --pair --share --drop "${DROP:-0}" \
  --device "$DEVICE" --tap-pids "$source_pid" --seconds 13 >"$work/a.log" 2>&1 & host=$!
sleep 5
"$B" record --pids "$host,$listener" --seconds 6 --threshold 0.3 | grep -E "offset|onsets"
wait
rm -rf "$work"
