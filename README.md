# AutoMulti

A native iPhone app that talks to an OBD-II adapter and reports what the vehicle actually said.

It is a measurement instrument, not a car-care app. The codebase is still called OpenCar, which is
the name of the desktop engine it is ported from; AutoMulti is what ships.

It never writes to the vehicle. It reads what SAE J1979 (standard OBD-II) defines, and — on ISO 15765-4
CAN cars from the VW group — it also runs a read-only manufacturer scan of the other control modules over
their own UDS (ISO 14229) services, reading each module's identity, software and fault memory. Both paths
send only read services: J1979 modes 01/03/06/07/09/0A, and UDS 0x22 (ReadDataByIdentifier) and 0x19
(ReadDTCInformation). That is enforced in code, not by convention — one allowlist, checked on the wire
(`Elm327Adapter.readOnlyServices`). It never writes, codes, resets, erases, unlocks SFD or attempts
security access; where a module's coding is locked it is shown as "locked" and left alone.

## What it does

- Connects to a **Bluetooth LE** OBD adapter (CoreBluetooth) or a **Wi-Fi** adapter (TCP).
- Initialises the ELM327 command interface and detects the bus protocol. Only ISO 15765-4 CAN is accepted;
  anything else disconnects with an explanation rather than a guess.
- Asks the vehicle which signals it supports (Mode 01 and Mode 06 support bitmaps) and polls only those.
- Decodes 20 standard PIDs and the four misfire monitors, each with its identifier, formula and source.
- Reads the VIN and the ECU names, and shows a VIN only when it has the ISO 3779 shape.
- Reads stored, pending and permanent fault codes (Mode 03 / 07 / 0A) on request.
- **Module scan (VAG: VW / Audi / Seat / Škoda / Cupra).** On 11-bit CAN, reads the manufacturer's control
  modules — ABS, airbag, cluster, doors, radar and more — at their own CAN addresses, over read-only UDS.
  Each module is shown by the name it declares for itself (DID F197), with its part/software/hardware
  numbers, coding (or "locked" behind SFD) and its own fault memory with status. A catalogue of known
  addresses ships in the bundle (`OpenCar/Resources/vag-module-catalog.json`) and names what it knows; the
  scan asks every address all the same (the catalogue, then 7E0–7E7 and 0x700–0x775). Faults are read with
  status mask 0x2D, so tests that have not run are counted, not listed as faults. Strictly read-only —
  services 0x22 and 0x19 only.
- **MARK**: one press stamps the instant you feel the car shake against what the engine was reporting.
- Shows every byte exchanged with the adapter, so a failure can be diagnosed instead of guessed at.

## iOS constraints that are not bugs

- **Bluetooth Classic (SPP) adapters cannot be used.** Apple requires MFi certification for that, so the
  cheap ELM327 clones that work on a laptop can never work on an iPhone. BLE and Wi-Fi are the only options.
- The iOS Simulator has no Bluetooth LE. Use a Wi-Fi adapter, or the fake ELM327 below, to test there.

## Layout

| Path | What is in it |
|---|---|
| `OpenCar/Core` | Pure logic: bytes, ELM327 parsing with ISO-TP reassembly, J1979 decoders, the signal registry. No UI, no I/O. |
| `OpenCar/Transport` | `BLEStream` (CoreBluetooth), `TCPStream` (Network.framework), and the buffer they share. |
| `OpenCar/Adapter` | The ELM327 command layer: AT initialisation, protocol detection, one request/response pair at a time. |
| `OpenCar/Session` | Connect → discover → poll, and the traffic log. |
| `OpenCar/UI` | SwiftUI screens and the instrument theme. |

The signal registry, the ELM327 parser and the J1979 decoders are deliberate ports of the desktop engine
(`opencar/engine/src/opencar/`), with the same keys, PIDs and formulas, so a reading here and a reading
there are the same number. Adding a signal in one place means adding it in the other.

## Build

The Xcode project is generated, so `project.yml` is the source of truth — edit that, not the `.xcodeproj`.

```sh
brew install xcodegen      # once
xcodegen generate
open OpenCar.xcodeproj
```

## Testing without a car

The desktop engine ships an ELM327 emulator. Run it on the Mac and point the app's Wi-Fi adapter at it;
the whole chain above the socket is then exercised exactly as it would be by a real Wi-Fi adapter.

```sh
cd ../opencar/engine && uv run python -m opencar --fake-elm 35000
```

Then in the app: Wi-Fi adapter → host `127.0.0.1`, port `35000` → Connect.

## Status

Verified against the desktop engine's ELM327 emulator, driven from the iOS Simulator: protocol detection,
Mode 01 and Mode 06 support bitmaps, 18 live signals, multi-ECU attribution, multi-frame (ISO-TP) replies,
VIN, ECU names, and a stored P0171 decoded through Mode 03.

English and Turkish, following the phone's language. Both files carry the same keys.

The adapter classifier that decides which scanned devices are OBD adapters has its own test: 18 cases over
real adapter names, advertised service UUIDs, and devices that must not match.

The VAG module-scan decoders (ISO-TP reassembly across the pending/positive sequence, the ASCII identity
fields, long-coding and the SFD-locked case, and the service 0x19 DTC parsing) are checked against real
multi-frame captures from an Audi A3 8Y (`automulti.com/docs/captures-audi-a3-8y/`). The module scan has
been run only against those captures, not yet on a phone against a live car.

**Not yet tested on a phone against a real car, and the Bluetooth path has never run at all** — the simulator
has no BLE radio. Everything proven so far went over Wi-Fi TCP. The target adapter is a Vgate iCar Pro 2S,
which advertises as `IOS-Vlink` and whose GATT layout is in `KnownGATT.layouts`.
