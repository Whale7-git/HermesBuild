# HermesBuild V10 architecture

This document defines the ownership rules for the V10 convergence. The
released build258 source tree is the behavioral baseline.

## Core ownership

Three product modules own durable facts.

### ConversationStore

`ConversationStore` owns the canonical transcript, tool records, recovery
archives, history boundary, cache activity, and the immutable projection sent
to SwiftUI.

Only a `ConversationStore` transition may replace canonical conversation
content. Views receive projections and never mutate the accumulator.

### MessageOutbox

`MessageOutbox` owns local message admission, queue rows, pending sends,
accepted Run receipts, attachment stages, pause state, storage health, and
every durable outbox transition.

Every state change persists before its new state becomes visible. Network
submission begins only after the corresponding local transaction succeeds.

### GatewayClient

`GatewayClient` owns HTTP, Server-Sent Events, protocol decoding, Run
capability checks, status probes, and server terminal evidence.

It does not mutate queue rows, conversation content, draft state, or UI
presentation.

## Presentation and orchestration

`NativeChatModel` is a read model and compatibility facade. It coordinates
the three core modules and publishes one immutable view state. It does not
hold a second copy of a durable field.

Cross-module workflows compare generation and transition tokens before
continuing. A stale callback cannot commit a later transition.

## Required invariants

- A message is accepted locally before any network side effect.
- An ambiguous non-idempotent POST is never automatically repeated.
- Accepted Run identity is persisted before pending delivery is retired.
- `unknown`, `absent`, and terminal Run evidence remain distinct.
- History content and execution evidence remain independent.
- User pause and recovery pause remain separate.
- Attachment bytes are staged and receipted before the chat POST.
- Instance, account, session, Run, and submission identity are checked
  before every durable write.
- Every cache is disposable. A corrupt cache becomes a miss and never blocks
  Outbox delivery.

## Deletion rules

- A replacement path must delete its predecessor in the same integration
  series.
- Temporary compatibility adapters may expose computed reads. They may not
  store a second mutable authority.
- Test-only behavior belongs in test support files, not production branches.
- File moves do not count as convergence unless state owners and write paths
  are also removed.

## Verification

The existing send-safety, queue, recovery, attachment, gateway, storage,
scroll, and UI contract suites remain the behavioral specification. The
release path remains the existing candidate IPA, automatic merge, candidate
promotion, Release verification, and Bark notification flow.

