#!/usr/bin/env bash
# Custom check: wake firstmate once release-ready appears in the signal directory.
if [ -e /tmp/fm-ss-replay.apnTyP/s22-signal/release-ready ]; then
  echo "release-ready file appeared in /tmp/fm-ss-replay.apnTyP/s22-signal"
fi
exit 0
