# Discovery loop autorelease regression

Run on macOS with the Xcode command-line tools.

```sh
python3 tests/discovery-autorelease/run.py
python3 tests/discovery-autorelease/run.py --source-ref upstream/master
```

The fixture runs the production `DiscoveryWorker.main` loop on an operation
queue with isolated discovery and event long-poll adapters. Each adapter
creates one autoreleased probe per call. After 10,000 polls in each path,
the fixture requires zero probes retained from earlier polls. A source
revision without per-poll drainage is expected to exit 1.
