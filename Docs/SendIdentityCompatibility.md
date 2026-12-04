# Send identity compatibility (PR #18)

The caller's messageID remains the UUID encoded in the existing message packet and ACK format. A retry of the same logical message must use the same ID and identical content. A genuinely new message needs a new UUID. This preserves the old receiver's bounded completed-message deduplication (300 seconds / 1,000 entries per assembler), including the case where delivery succeeded but the ACK was lost. A completed send does not occupy a sender reservation; an active duplicate is rejected. Central temporarily rejects same-ID reuse while an old physical ATT write is outstanding, then permits retry once that write drains or the connection is cleaned up.

Each local reservation has a fresh generation for timer/callback validation. A generation is NOT transmitted. Consequently a delayed ACK for a reused UUID after final submission cannot be distinguished from a current ACK; this is acceptable only if the UUID denotes the same logical content. The old protocol cannot provide stronger guarantees for arbitrary UUID reuse, deduplication after receiver cache eviction, authentication, or process restart. No wire-protocol change is authorized by this PR.

Peripheral callback matching keeps the existing characteristic UUID contract, requiring a live local characteristic rather than assuming callback object identity. Local send-loop tokens and timer tokens protect reentry and cancellation. Real CoreBluetooth callback ordering, old service events, valid subscription handling, and mixed-version communication remain required QA tests. Central's current-characteristic identity checks also require Apple runtime verification.

No main merge, release, or BLE Messenger integration without separate approval.
