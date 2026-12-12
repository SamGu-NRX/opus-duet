#!/bin/bash
# Refuses to let an audible test run unless the default output is the built-in speakers and muted.
set -euo pipefail
settings=$(perl -e 'alarm 8; exec @ARGV' osascript -e 'get volume settings') || { echo "coreaudiod not answering"; exit 3; }
case "$settings" in
  *"output muted:true"*) ;;
  *) echo "refusing: output not muted ($settings)"; exit 4 ;;
esac
device=$(perl -e 'alarm 15; exec @ARGV' system_profiler SPAudioDataType 2>/dev/null | awk '/^        [^ ].*:$/{name=$0} /Default Output Device: Yes/{print name}' | sed 's/^ *//; s/:$//')
if [ "$device" != "MacBook Pro Speakers" ]; then
  echo "refusing: default output is '$device'"
  exit 5
fi
echo "ok: $device muted"
