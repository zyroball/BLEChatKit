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

A true return from `send` means the queue accepted the message. Older
documentation described Peripheral enqueue as completion. Use
`onSendCompleted` for success and `onSendFailed` for terminal failure.

For messages accepted by `BLEChatManager.send`, both directions report
`onSendCompleted` when the sender receives a matching transport ACK.
The receiver generates this ACK after reassembly and decoding. A Peripheral
enqueue event only reports progress. Direct raw writes have no message ACK.
If your workflow requires confirmation of storage, processing or user action,
implement a separate application response.

| Sender | ACK wait per attempt | Timer starts after |
| --- | ---: | --- |
| Central | 30 s | Successful write response for the last chunk |
| Peripheral | 15 s | CoreBluetooth accepts the last notification via `updateValue` |

These are the existing compatibility defaults. Shortening the Central wait could
trigger extra retransmissions, while lengthening the Peripheral wait would delay
failure reporting. The two paths have different completion signals. Neither
value is a measured optimum or an end-to-end delivery deadline.

- If no ACK arrives and the route remains usable, retry the same ID and data up
  to three times. Each attempt has its own wait. Four full waits total 120 s
  or 60 s respectively, plus queueing, transfer and scheduling time. Disconnects
  and transport errors may terminate a send sooner.
- A matching late ACK can complete a still-pending send during a retry. After a
  terminal callback the send is closed. Missing ACKs do not prove non-delivery.
  Internal ACK packets have a separate queue budget and never produce their own
  application send failure. A link failure can still fail other pending sends.
- Partial messages expire after 30 s of inactivity. Completed IDs are retained
  for up to 300 s of inactivity and 1,000 entries per manager. Each valid
  duplicate refreshes its entry. Long transfers, eviction or restarts can
  exceed this protection. Use a fresh UUID for new content. See
  [send identity and delayed ACKs](Docs/SendIdentityCompatibility.md).

## Connection state and lifecycle

`connectionState(for:)` reports `.connected` while the peer subscribes to the
local Peripheral. Otherwise it reports the Central state (default
`.disconnected`). The connection-state delegate tracks Central transitions,
so it can report a disconnect while the other route is still usable.
Use `isReady(for:)` for sending. Either a local subscription or a prepared
Central route suffices. A Central connection alone can still be preparing GATT.

`stop()` clears both Ready sets, reports NotReady for each previously ready
peer, stops scanning, requests Central disconnects and stops advertising with
service removal. Physical disconnects are asynchronous. A reentrant `start()`
waits for local cleanup. Starting resumes discovery and advertising when
Bluetooth is available. The app still chooses which discovered peers to connect to.

When changing the advertised name, the Peripheral waits up to ten 100 ms
intervals for the old advertisement to stop. If the old name remains active,
`chatManagerDidFail` reports NSError domain `BLEChatKit`, code 1015 once.
A newer change, stop or radio shutdown invalidates earlier polls. To retry the
same name, stop and start the manager when interrupting connections is acceptable.

Debug builds include transport details. Release diagnostics use fixed error
descriptions without peer names, IDs or payloads. Delegate errors still carry
their original details. Applications control their own logging.

## Security and trust boundaries

Treat nearby devices, advertised names, RSSI, peer identifiers and incoming
payloads as untrusted. A nearby device can advertise the same service or send
unexpected messages. Discovery, Ready and transport ACKs do not authenticate
a user or prove that the intended recipient processed a message.

The message characteristic supports writes and notifications without requiring
encrypted access in its configuration. BLEChatKit does not require pairing or
provide application-layer encryption, authenticated message integrity or
persistent replay protection. Any link protection depends on the platform and
connection. Packet validation and duplicate suppression are transport features.

Applications must authenticate peers, authorize actions and validate payload
types, lengths and content before use. Protect sensitive data with an
established authenticated encryption protocol and manage keys and replay
protection at the application layer. Avoid sensitive data in advertisements
and logs.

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

### Initial Central connection timeout

Each explicit `connect(to:)` request has a 10 s deadline from submission
until the Central observes `didConnect`. At or after the deadline the
attempt fails with NSError domain `BLEChatKit`, code `1016`, and
`userInfo["BLEChatKitDeviceID"]` (the peer UUID string), via
`chatManagerDidFail`. A timed-out request is cancelled, not retried.
If the link is still unconfirmed after 5 more seconds, it remains
disconnecting; another request is blocked until CoreBluetooth confirms
termination or Bluetooth becomes unavailable. Late success never starts
GATT discovery. Explicit cancellation/stop invalidates the deadline without
reporting an initial timeout. Timers are per peer and run on the main queue;
callbacks and timers may be delayed while the app is suspended or busy.
A successful link transitions to the existing GATT preparation recovery;
its internal bounded retry policy is unchanged. Applications own new
connection requests and should wait for the Central disconnected state delegate
before retrying (the aggregate connectionState may still show connected via the
Peripheral route). Initial connection terminal errors are delivered before the
Central disconnected state, so a synchronous retry from that state cannot
receive the old attempt's error afterward. If termination is observed at or
after the deadline before the timer runs, the Central reports disconnecting,
then the timeout, then disconnected without another radio cancel request. CoreBluetooth callbacks do not carry attempt tokens; cached
object identity and physical state are checked before accepting termination.
