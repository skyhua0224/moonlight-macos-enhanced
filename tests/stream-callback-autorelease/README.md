# Stream callback autorelease regression

Run on macOS with the Xcode command-line tools.

```sh
python3 tests/stream-callback-autorelease/run.py
EXTRA_CFLAGS=-O2 python3 tests/stream-callback-autorelease/run.py
python3 tests/stream-callback-autorelease/run.py --source-ref upstream/master
```

Use `--source-ref` with a revision that contains the same callback entry points.
A revision with unpooled callbacks is expected to exit 1.

The fixture compiles the production connection map, lookup, video submission,
status, logging and DualSense output extension callbacks against isolated
adapters. It measures live heap growth across 100,000 calls per case on a plain
pthread. It checks that the map keeps each connection alive until
unregistration and that status, logging and DualSense events reach their
handlers.

The runner also checks for a pool around each recurring common-c callback
body (including audio, HDR, controller, clipboard, resolution and remote
text context) and the AVAudioEngine microphone capture tap. Setup, start,
stop, stage and termination hooks run a bounded number of times per session.
