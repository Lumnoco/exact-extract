# Core — the Exact Extract Swift package

Eight targets, no external dependencies. That is deliberate: everything here
builds and tests on macOS with `swift test`, with no simulator, no device, no
signing and no network.

| Target | What it is |
|---|---|
| `ExactExtractCore` | **Pure and synchronous.** Modbus RTU framing and CRC-16/MODBUS for the Wendougee Lita per [`docs/04-protocol.md`](../docs/04-protocol.md), plus the telemetry, brew-curve and Bookoo codecs. No CoreBluetooth, no I/O, no async, no shared state. Bytes in, bytes out. |
| `ExactExtractTransport` | Everything that talks: the `PeripheralLink` seam, `CoreBluetoothCentral`, the simulators, `LitaSession`, the command queue, the safety gate. |
| `ExactExtractStore` | SQLite shot history and CSV/JSON export, on stdlib `SQLite3`. |
| `ExactExtractSync` | Syncs the store with a CouchDB on the Pi over plain HTTP. Depends on the store, never the reverse, so recording has no network in its path. Its tests run against an in-memory server; see a research note that is not in the public release. |
| `SyncAcceptance` | The two-device sync check against a real `couchdb:3`. Needs Docker, so it is not a test target. Run it via `tools/sync_acceptance.sh`. |
| `ExactExtractEmulator` | A Lita with a clock and a shot, a Milo behind it, seeded fault injection, and a bench that drives machine, grinder and scale off one scripted scenario. Separate from the transport so the shipping app links a radio and the tests link a machine. See [`docs/14-emulator.md`](../docs/14-emulator.md). |
| `BLEEmulator` | That emulator in BLE peripheral role, advertising the real Lita GATT from a Mac. Run it via `tools/ble-emulator.sh`, never `swift run` — same reason as `BLEProbe`. |
| `BLEProbe` | A macOS executable that checks the transport against real hardware. Run it via `tools/ble-probe.sh` — **never** `swift run`; the script's header explains why (macOS attributes Bluetooth to the responsible process, which from a shell has no usage description, and the process is killed before `main()`). |

**The `import CoreBluetooth` line is the boundary.** `ExactExtractCore` has none
and must keep none — that invariant is what lets the whole protocol be tested
without a radio.

## Running the tests

```
cd Core
swift test
```

[Swift Testing](https://developer.apple.com/documentation/testing) (`@Test` /
`#expect`). Use Swift Testing for new tests here, not XCTest. The expected total
is `swift.total_tests` in [`tools/test-baseline.json`](../tools/test-baseline.json)
— deliberately not written here, because a count in a README goes stale.

**`swift test` prints one run summary per test target — four of them.** Reading
only the last one, which is what piping the run through `tail` leaves you with,
reports a single target's tests as if they were the whole suite. Redirect to a
file and grep for `Test run with` instead. `tools/check_test_counts.py` asserts
the exact total on every `tools/verify-local.sh` run and in CI, so **adding tests
means editing `tools/test-baseline.json` in the same commit**; the failure
message carries the number to write. The *number of summaries* is deliberately
not asserted — it is toolchain-dependent.

## Layout

```
Sources/ExactExtractCore/
  CRC16Modbus.swift       CRC-16/MODBUS: init 0xFFFF, poly 0xA001, appended
                          little-endian; compute / append / validate
  ModbusTypes.swift       function codes, exception codes, ModbusError,
                          parsed request + response types, wire limits
  ModbusEncoder.swift     frame building: FC01, FC03, FC05, FC06, FC10
  ModbusDecoder.swift     frame parsing: responses (and requests, for tests and
                          capture replay); CRC-checked, exception-aware
  ModbusChunker.swift     splits a large FC10 write into individually valid
                          frames that fit a given MTU
  LitaAddresses.swift     the coil/register addresses confirmed in docs/04, plus
                          named commands (pressShot, readTelemetry, …)
  LitaTelemetry.swift     the 0x057C block: byte offsets → named fields, with
                          the scaling flags stated rather than defaulted
                         
  BrewCurve.swift         the typed curve model: 4 recipe slots, each a header
                          plus up to 18 DE1-shaped stages
  BrewCurveCodec.swift    that model ↔ the vendor's register layout
  BrewCurveDocument.swift curve JSON import/export, versioned
  BookooCodec.swift       the Bookoo Themis Ultra scale's own protocol —
                          the one protocol here validated against real
                          hardware
  StopAtWeight.swift      predictive stop-at-weight: flow-rate extrapolation
                          with a measured noise floor

Tests/ExactExtractCoreTests/
  CRC16ModbusTests        check vectors, byte order, single-bit corruption
  GoldenFrameTests        every documented frame, byte-for-byte + round trip
  ModbusEncoderTests      frame layout, endianness, quantity/range rejection
  ModbusDecoderTests      responses, exceptions, truncation, CRC and slave checks
  ModbusChunkerTests      167-register curve slots reassembling at many MTUs
  LitaTelemetryTests      offsets and scaling, pinned to the Python reference
  BrewCurveTests          model + codec, pinned to tools/curve_codec.py
  BrewCurveDocumentTests  JSON round trip and version handling
  BookooCodecTests        frames captured from the physical scale
  StopAtWeightTests       the prediction, and when it refuses to predict
```

```
Sources/ExactExtractEmulator/
  Scenario.swift          the scripted-run format: two timelines, decoded units,
                          mandatory provenance
  ScenarioLoader.swift    JSON loading, and the refusals — an unlabelled or
                          unsorted scenario does not load
  TelemetryEncoder.swift  decoded fields → the 0x057C register block; the exact
                          inverse of the shipping decoder, tested by round trip
  EmulatedLita.swift      a Lita with a clock and a shot; PeripheralLink
  EmulatedMilo.swift      the grinder as state behind the machine — FF55 for
                          grind/pair/link, Modbus for the auto-link params
  FaultProfile.swift      drops, checksum corruption, exceptions, latency, MTU
                          squeeze, scheduled radio failure
  SeededRandom.swift      SplitMix64, so a failing fault run replays from a seed
  EmulatorBench.swift     machine + grinder + scale on one clock

Sources/BLEEmulator/
  main.swift              argument parsing, and the SIMULATED banner
  PeripheralHost.swift    CBPeripheralManager advertising the Lita GATT
```

## Two things that are easy to get wrong

**Endianness is mixed.** Every 16-bit value *inside* a frame — address,
quantity, register value — is big-endian. The CRC appended at the end is
little-endian. A frame that has these the same way round is wrong.

**Chunking happens at the Modbus layer, not the ATT layer.** A brew-curve slot
is 167 registers, 343 bytes as one FC10 frame, far past any BLE write. Do not
slice one long frame across packets: `ModbusChunker` emits a sequence of
*separate* FC10 frames, each with its own start address, byte count and CRC.
The MTU is a parameter — CoreBluetooth reports the negotiated value via
`maximumWriteValueLength(for:)`; do not hardcode it.

**167, not 334.** The 334 is a doubling artefact of our analysis tooling: integers read out of
map literals printed doubled. A slot is 167 registers at one of four bases
(`0x0800/0x0A00/0x0BE8/0x0DE8`), and those four bases are four independent
stored-recipe slots — one per physical shortcut key — not four segments of one
curve. Inside a slot: a 7-register header, then a 6-register stage record every
9 registers, so `8 + 9·17 + 6 = 167` and a slot holds up to **18** stages. See
A research note that is not in the public release. ⚠️ A doubled count is the easy
mistake here: check any copy of these numbers against that note.

**`maximumWriteValueLength(for: .withResponse)` is not an MTU.** It returns 512
— the GATT maximum *attribute* length, i.e. the long-write ceiling. Only
`.withoutResponse` reports MTU − 3 (244 on the Bookoo, ATT MTU 247). Using the
with-response number made the chunker build 255-byte FC10 frames, which become
ATT long writes that cheap Ai-Thinker/HLK stacks often do not implement. Fixed
by taking the `min()` of the two. **No unit test can catch this class
of bug** — the simulator answers from a stored integer, so it agrees with
whatever the code assumes. That is what `BLEProbe` is for.

```swift
let chunks = try ModbusChunker.writeRegisters(
    address: LitaRegister.curveSegmentBases[0],
    values: encodedSegment,
    attMTU: peripheral.maximumWriteValueLength(for: .withoutResponse) + 3)
for chunk in chunks {
    peripheral.writeValue(Data(chunk.frame), for: writeCharacteristic, type: .withoutResponse)
}
```

## Golden frames

`GoldenFrameTests` asserts every frame quoted in `docs/04-protocol.md` builds
byte-identical — start/stop shot, both cleaning actions, free mode, and both
status-block reads. These came out of the vendor app, so they are the contract:
if one of them changes, the machine is being told something the stock app never
says. Treat a failure there as a bug in this package, not a stale test.

## Deliberately not in `ExactExtractCore`

- **Anything that talks.** Retry policy, command queueing, connection state and
  the safety gate live in `ExactExtractTransport`, where
  a research note that is not in the public release has firm opinions: drive state from what the
  machine reports, never from what you sent.
- **Guesses.** Telemetry decoding and curve encoding *are* here now — they were
  excluded until the telemetry-block decode and the curve-encoding decode decoded them from the official app's behaviour,
  and each has a Python reference codec in `tools/` that reads the same golden
  vectors Swift transcribes as literals (`Core/Package.swift` declares no test
  resources, so Swift cannot read the JSON itself). That transcription used to
  be an unchecked act of faith: nothing ran the two copies against each other.
  For telemetry it now is checked — `tools/test_golden_vector_parity.py`
  parses the literals back out of
  `Core/Tests/ExactExtractTransportTests/TestSupport.swift` and fails if they
  no longer match `tests/vectors/telemetry-057c.json`. The same module now
  covers curve encoding too: it parses the `*Ops` literals out of
  `BrewCurveTests.swift` and asserts they still equal the `ops` arrays in
  `tests/vectors/curve-encoding.json`. Both checks have been verified to fail
  on injected drift, and both assert a minimum match count so a parser that
  stops matching fails loudly instead of passing vacuously. One gap remains:
  `examples[3]`, the free curve, is described in the vector file by block
  addresses rather than an `ops` array, so it is pinned in Swift but not yet
  cross-checked. The rule that
  kept these codecs out has not changed: nothing lands in the layer everything
  else trusts on a guess. The three telemetry scaling flags come from the
  cloud device record rather than BLE, so `TelemetryFlags` has **no**
  defaults — a wrong one is a clean 10× error, and the belief is stated in
  exactly one place.
