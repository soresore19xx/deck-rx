#!/bin/bash
# === Claude origin ===
# Created/placed by Anthropic Claude Code at: 2026-08-23-183000
# Builds and runs the standalone receiver's tests. Same bare swiftc the app is
# built with, so there is only ever one toolchain to keep working.
# ====================
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
# Never the user's own settings. Several of these construct a LocalRadio,
# whose config setter saves, and on 2026-09-10 that twice replaced a working
# host with the loopback default while the app was in use.
export DECK_RX_RECEIVER_CONFIG="$(mktemp -d)/receiver.json"
# Same for the per-station gains (GainSearch.swift).
export DECK_RX_GAIN_MEMORY_PATH="$(dirname "$DECK_RX_RECEIVER_CONFIG")/gain-memory.json"
# And the stations kept in mono.
export DECK_RX_STATION_MONO_PATH="$(dirname "$DECK_RX_RECEIVER_CONFIG")/station-mono.json"
# And never the real sync hub.
export DECK_RX_SYNC_HUBS=""
# And never the real antenna selector (the selector tests name their own fakes).
export DECK_RX_ANTSEL_HOSTS=""
export DECK_RX_SYNC_STATE="$(dirname "$DECK_RX_RECEIVER_CONFIG")/sync-state.json"
OUT="$HERE/.tests-bin"

# The receiver sources, plus FreqView for its formatting and SpectrumView for
# the rule that decides when the display stops holding a window of its own.
# main.swift and the rest of the views stay out — they would drag in a second
# `main`. Neither of these two holds top-level code, and both carry exactly the
# kind of rule that is cheap to get wrong and silent when it is.
SRC="Sources/LocalRadio.swift Sources/GainSearch.swift Sources/Sync.swift Sources/AppServer.swift Sources/SpyClient.swift \
     Sources/FFT.swift Sources/AMDemod.swift Sources/BrickWall.swift Sources/Demods.swift Sources/AutoNotch.swift Sources/AudioNr.swift \
     Sources/AudioSink.swift Sources/AudioLeveling.swift Sources/IqNr.swift \
     Sources/StationLabel.swift Sources/RadioConfig.swift Sources/DeviceSettings.swift Sources/PresetStore.swift Sources/AntennaSelector.swift \
     Sources/Receiver.swift Sources/SpectrumFeed.swift Sources/Platform.swift \
     Sources/FreqView.swift Sources/SpectrumView.swift \
     Sources/IQSource.swift Sources/RtlTcpClient.swift Sources/WefaxDecode.swift"

echo "==> building tests ..."
if ! ( cd "$HERE" && swiftc $SRC Tests/DeviceSettingsTests.swift Tests/RtlTcpTests.swift Tests/ChannelTests.swift Tests/AntennaSelectorTests.swift Tests/main.swift -o "$OUT" \
        -framework AppKit -framework Network -framework AVFoundation -framework Accelerate ); then
  echo "ERROR: test build failed"; exit 1
fi

echo "==> running ..."
"$OUT"
rc=$?
rm -f "$OUT"

# The one piece of C that is ours inside libairspyhf (rtlusb/airspyhf.patch
# includes it): the slow DC removal for broadcast FM. Needs nothing fetched.
echo "==> dc_test ..."
if ( cd "$HERE" && xcrun clang -O2 -Wall -I rtlusb Tests/dc_test.c -o "$OUT-dc" -lm ); then
  "$OUT-dc" || rc=1
  rm -f "$OUT-dc"
else
  echo "ERROR: dc_test build failed"; rc=1
fi
exit $rc
