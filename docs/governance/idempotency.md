# Governance: Idempotency & Webhooks (Authoritative)
Defines receipt-first webhook processing, event identity, and uniqueness constraints.

## Receipt-first pipeline (MUST)
1. Verify the signature against the raw body at ingress.
2. Persist the verified receipt through the payments domain before enqueueing its processing job.
3. Normalize the event in the worker and apply financial effects once.

## Canonical identities (MUST)

### WebhookReceipt.idempotency_key (MUST)

For new receipts use `"#{provider}:#{provider_event_id}"`. Reject a missing
event ID. The payload hash detects conflicting deliveries. A request key
provides request metadata and can be shared by distinct Stripe events.

Enforce database uniqueness on both `idempotency_key` and
`(provider, provider_event_id)`. Look up legacy receipts by the latter pair
without rewriting their stored keys.

### ProviderEvent.provider_event_key (MUST)
Purpose: dedupe normalized events (post verification).

Canonical:
`provider_event_key = "#{provider}:#{provider_event_id}"`

Uniqueness:
- DB unique index on `(provider, provider_event_id)` OR on `provider_event_key`

## Duplicate semantics (MUST)
- Matching redelivery preserves the original receipt and verification evidence. Repair a missing processing job when eligible. A successful acknowledgement does not establish payment.
- Reject conflicting payload hashes for the same provider and event ID.
- Reuse a previously normalized event after interruption. Check the original payment application before applying any financial effect. Never repeat an applied effect.
- Optional: create an AuditLog entry noting duplicate receipt/event (scrubbed metadata only).

## Required fields (recommended)
WebhookReceipt:
- provider
- idempotency_key (unique)
- received_at
- raw_body (sensitive; retention-governed)
- headers_subset (sensitive; retention-governed)
- payload_sha256 (always keep)
- verification_status

ProviderEvent:
- provider
- provider_event_id
- provider_event_key
- event_type
- occurred_at
- receipt_id (fk)
- payload_sha256
- normalized_payload (scrubbed; optional)

## Coupling to retention (MUST)
- Raw payload retention is time-limited.
- payload_sha256 and minimal metadata persist beyond raw payload purge.
