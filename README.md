# BLEChatKit

BLEChatKit is a Swift Package for building Bluetooth Low Energy (BLE) communication features on iOS and macOS using Apple's CoreBluetooth framework.

## Features

- BLE Central and Peripheral communication
- Message chunking and reassembly
- Packet encoding and decoding
- Message size and buffer limits
- Connection state management
- Message send completion callbacks

## Message Delivery Semantics

BLEChatKit currently uses different send completion
semantics depending on the communication direction:

- **Central → Peripheral:** Send completion is reported
  after an acknowledgment (ACK) is received from the
  Peripheral.
- **Peripheral → Central:** Send completion is reported
  when all message packets have been enqueued for
  notification delivery. This does not guarantee that
  the Central has received or processed the message.

Applications requiring confirmed delivery in both
directions should implement additional application-level
acknowledgment handling.

## Requirements

- iOS 14.0+
- macOS 12.0+
- Swift 6.0 toolchain or later

## Installation

Add BLEChatKit to your project using Swift Package Manager.

Repository:

`https://github.com/zyroball/BLEChatKit`

Then import the package:

```swift
import BLEChatKit
```

## Testing

BLEChatKit includes unit tests covering packet encoding, message assembly, invalid packets, timeouts, and buffer limits.

## Status

BLEChatKit is under active development. Public APIs and compatibility may change before the first stable release.

## License

BLEChatKit is released under the MIT License.
See [LICENSE](LICENSE) for details.

### Automatic GATT preparation recovery

After a Central link connects, BLEChatKit watches service discovery, message
characteristic discovery and notification subscription. A missing or unusable
attribute, setup error or missing callback triggers bounded recovery for that
peer. Service Changed first uses in-place rediscovery. Each setup step and
reconnect has a 10 s timeout. After confirmed disconnection the Central
drops its cached reference, uses a fresh discovery or retrieves the peer by
identifier, and retries after 1 s and then 2 s at most. The episode has a 60 s
budget. If cancellation is unconfirmed after 5 s it stops without opening a
second link. Timers run on the main queue and may be delayed during suspension.

Explicit disconnect, manager stop and Bluetooth unavailability cancel recovery.
Ordinary link loss, notification disablement after Ready and missing message
ACKs alone do not start it. Applications can still request a new connection.
Avoid calling connect on every advertisement if you want retries to stay bounded.
Existing connection state callbacks report transitions. Exhaustion uses
chatManagerDidFail (BLEChatKit 1013). Pending sends on the affected route fail
once and are not automatically resubmitted. Ready indicates transport readiness
only. No OS cache is forcibly cleared, and CoreBluetooth may return cached
objects again. Recovery is best effort and does not guarantee delivery.
