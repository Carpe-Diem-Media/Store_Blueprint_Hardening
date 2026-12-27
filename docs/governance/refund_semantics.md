# Governance: Refund Semantics (Authoritative)
Refunds are high-risk. This document pins refund behavior, evidence, idempotency, and order/payment interlocks.

## 1) Refund principles (MUST)
1) Refunds MUST be **evidence-based**: every refund produces durable records that explain what happened.
2) Refunds MUST be **idempotent**: retrying the same refund request MUST NOT double-refund.
3) Refunds MUST be **authorized**: require role + step-up.
4) Refunds MUST be **consistent** with order/payment state machines.

## 2) Refund types
- full_refund: refund entire paid amount
- partial_refund: refund a portion (by amount and/or by line items)
- shipping_refund: refund shipping component (may be part of partial)

## 3) State machine interlocks (MUST)

### 3.1 Order interlock
An order may transition to `refunded` only when:
- the payment provider confirms refund success (or refund is otherwise finalized), AND
- the sum of successful refunds equals the refundable amount (definition below)

### 3.2 PaymentIntent interlock
A refund is allowed only when:
- PaymentIntent state is `succeeded` (or equivalent paid state), AND
- the refund amount does not exceed refundable amount

Forbidden:
- refunds based on a pending, failed or cancelled intent alone

### 3.3 Paid linked replacements

Cross-order requests are limited to [physical](checkout_interlocks.md#44-linked-physical-replacement), digital-only and [subscription-only](checkout_interlocks.md#47-subscription-only-replacement-allocation) replacements. The paid application and full allocation of a certified Test Mode charge establish payment. The intent stays on the cancelled original and does not transition. Require current stepped-up admin or super admin authority under the intent lock, even for local recording. System requests and refund-reservation-only proof cannot use this exception.

Match the original setup expiry, cancellation, owner, exact successful certification, transaction, reference, ZAR amount and intent to the allocation and the replacement's canonical application, owner and finalized total. Reject missing or conflicting evidence. Use the replacement's existing refundable base and reservation rules. An additional charge on the same reference remains independent.

For subscription-only replacements, every line must have a start on this allocation with consent bound to the same owner, original intent and funded transaction. Staff may record partial or full requests before or after activation. A request reserves the amount under §4. It cannot authorize dispatch, provider lookup or settlement, even when ordinary dispatch is enabled. Recording leaves the paid order, activation schedule, access and renewal terms unchanged.

For physical and digital-only replacements, the ordinary default-off Test Mode dispatch freezes the allocated transaction. Verify that identity on claim and receipt recovery. Apply a successful adjustment only to the replacement. Serialize the final balance check on that order and commit its full-refund transition with the refund and adjustment. Never release the allocation into the late-charge balance.

For a digital-only replacement, reject shipping refunds and line targets outside the replacement. A full refund request must specify the entire original refundable base without line targets. A remaining balance after a partial refund still uses partial scope. Only a zero successful balance under the replacement lock establishes full settlement. Use the ordinary download revocation policy. Apply the policy in the settlement transaction under the replacement order lock shared with grant issuance. A full refund revokes every active grant on the replacement. A delayed or repeated issuance must respect completed refunds and must never restore revoked access.

## 4) Refundable amount definition (MUST)
For finalized orders, including linked replacements, use the lesser of the captured amount and the finalized grand total. Requested, submitted and successful refunds reserve against that base. Only successful refunds count toward the final order transition.

For orders without finalized totals, the Phase-12 fallback uses immutable snapshot evidence:
- `snapshot_total_minor_excl_tax_shipping = sum(order_line_items.net_line_total_minor) + sum(order_adjustments.amount_minor)`
- `refundable_base_minor = min(payment_intent.amount_received_minor, snapshot_total_minor_excl_tax_shipping)`
- `refundable_remaining_minor = refundable_base_minor - sum(successful_refunds_minor)`

Refund requests MUST NOT exceed `refundable_remaining_minor`.
Tax/shipping refund semantics are deferred to Phase 13.
Refund currency MUST match payment intent currency; mismatch returns `CURRENCY_MISMATCH`.

## 5) Evidence model (MUST)
Introduce refund evidence resources (names may vary, but semantics must hold):

### 5.1 Payments.Refund
Fields (baseline):
- id (uuidv7)
- order_id
- payment_intent_id
- refund_ref (customer-facing ref optional)
- requested_amount_minor
- currency
- reason (enum/string)
- status: requested | submitted | succeeded | failed | cancelled
- provider_refund_id (nullable, unique per provider)
- idempotency_key (unique)
- requested_by_user_id (actor)
- requested_at

### 5.2 Payments.RefundAttempt (optional)
If providers require multi-step or retries, store attempts separately.

### 5.3 Orders.RefundAdjustment (optional)
Record refund as an additive adjustment evidence record (recommended) rather than mutating historical totals.

## 6) Idempotency keys (MUST)
Refund requests MUST have deterministic idempotency keys.
Canonical:
- `idempotency_key = "refund:order:<order_id>:amount:<amount_minor>:reason:<reason>:scope:<scope_hash>"`

Where scope_hash is deterministic based on:
- line item ids (if refund-by-lines) sorted by UUID binary sort and hashed
- else a stable sentinel for “order-level refund”

DB uniqueness:
- unique index on refunds.idempotency_key
- unique constraint on (provider, provider_refund_id) if provider ids exist

Mismatch rule:
- if same `idempotency_key` is reused with different immutable refund fingerprint
  (scope_hash + requested_amount_minor + currency + reason),
  return `IDEMPOTENCY_KEY_REUSE_MISMATCH` and perform no side effects.

## 6.1 Concurrency lock (MUST)
Refund request flow MUST serialize concurrent requests by locking the target payment intent row:
- open transaction
- `SELECT ... FOR UPDATE` on `payment_intents` row
- compute remaining refundable and write/refetch refund evidence while lock is held

This is mandatory to prevent concurrent overshoot of refundable bounds.

## 7) Authorization + step-up (MUST)
- Refund actions require roles: admin or super_admin
- Refund actions MUST require step-up (see step_up.md)
- Support role is forbidden from initiating refunds (read-only)

## 8) Webhook processing (MUST)
- Provider refund events MUST be processed receipt-first and idempotently (same as payments).
- Refund state transitions MUST happen in Oban worker, not in controller.

### 8.1 Paystack Test Mode dispatch and recovery (MUST)

- Dispatch defaults off. When enabled for a configured Test Mode integration, only a new stepped-up admin or super-admin request for a one-time ZAR checkout may create dispatch work. Store records the approved amount, integration and single certified purchase transaction in the refund transaction. Missing or conflicting certification blocks that request.
- Orders containing any subscription line retain ordinary refund recording without dispatch. System remediation and replay of existing requests cannot create dispatch work.
- Cancellation must commit before the Paystack submission claim. The worker locks the refund and commits the first claim and `submitted` state before making at most one POST outside the transaction. A claim means the provider may have been reached. A crash even before the POST leaves the amount reserved.
- Each later claim permits only a GET by the same refund reference. A signed receipt may trigger verification. The scheduled worker can settle without a receipt using the same exact lookup, recording a separate lookup attempt. Match Test Mode, integration, transaction, reference, ZAR amount and any bound refund ID. Bind the returned ID before settlement.
- Only verified `processed` or `failed` results settle a refund. Commit success and the unique negative adjustment together. Preserve the reservation on ambiguous or pending results. Each sweep claims up to ten due rows. Delays double from one minute. After ten claims, stop automatic polling and escalate incomplete rows for manual review.

## 9) Partial refund allocation (MUST)
If refund is line-item scoped:
- Use deterministic allocation rules similar to pricing_determinism:
  - allocate by line totals or explicit line targets
  - remainder pennies distributed by line item id UUID binary sort

## 10) Error semantics (MUST)
- STEP_UP_REQUIRED: no recent step-up
- FORBIDDEN: role not allowed
- REFUND_NOT_ALLOWED: wrong order/payment state
- REFUND_EXCEEDS_REFUNDABLE: amount too high
- REFUND_DUPLICATE: idempotent duplicate request (NOOP or returns existing refund)
- IDEMPOTENCY_KEY_REUSE_MISMATCH: idempotency key reused with non-equivalent payload
- CURRENCY_MISMATCH: refund currency does not match payment intent currency
- PAYMENT_PROVIDER_REFUND_FAILED: provider declined/failed
- VALIDATION_ERROR: bad inputs

## 11) Test gates (MUST)
1) Refund requires step-up and correct role.
2) Duplicate refund request with same idempotency key does not double-refund.
3) Partial refund cannot exceed refundable amount.
4) Refund webhook replay is NOOP (no double transitions).
5) Order transitions to refunded only when refunds reach refundable_total.
6) Refund evidence records exist and are immutable after success (no update/destroy beyond state machine transitions).
7) A Paystack subscription purchase refund persists with zero dispatch rows. A system request and replay cannot initiate dispatch.
8) Cancellation before claim suppresses the POST. A stale cancellation after claim fails. Lost responses, empty lookups and missing events permit no second POST.
9) Exact lookup can settle full and partial refunds once without a receipt. A mismatched integration cannot settle. Exhaustion stops polling and preserves the reservation.
10) Replacement requests reject missing or mismatched allocations and scoped proof. For physical and digital-only replacements, partial and full settlement, retry, receipt replay and additional charges preserve the cancelled original and one adjustment per success.
11) Subscription replacement requests share one balance under contention. Replay cannot dispatch, settle, or affect access or renewal. A different transaction on the same reference cannot fund the request.
12) Digital replacement settlement uses the allocated charge and revokes only the grants in scope. Grant replay cannot undo revocation.

### 11.1) Verified late Paystack Test Mode checkout charges

An unapplied charge has a separate refund ledger. Refund approval and settlement cannot create an ordinary refund, apply payment, change inventory, grant access, activate subscriptions or trigger fulfillment. The original order stays cancelled and the intent stays linked to it.

- Only a current admin or super admin with [recent server-issued proof](step_up.md) may approve. Require explicit approval, customer contact and confirmation of their wishes, a reason and a positive integer amount in ZAR cents. Support has read access only.
- Lock the order then the intent. Recheck access, exact certified Test Mode verification, absence of an application, cancellation and committed setup expiry. A pending hold or unproven cancellation cannot qualify.
- Use one balance per intent and provider transaction across all certifications. Outstanding equals gross less verified processed refunds and funds allocated to a replacement. Keep allocations separate from refund settlement. Available equals outstanding less local and pending reservations. Failed amounts leave the reservation total only after exact verification. Reject stale available amounts and amounts over the balance. Never pool transactions.
- Append the actor, UTC approval time, request UUID, exact charge and certification, amount, gross, prior availability, customer confirmation and reason. Commit a separate audit entry without the reason or provider identifiers in the same transaction. Replaying the same request for that actor, charge, amount, prior availability, trimmed reason and submission integration (or local only) returns the original reservation. Reject changed requests.
- Dispatch defaults off. The late gate requires the existing Test Mode adapter gate, enabled provider, restricted test credentials and a positive integration ID. Only a new approval that explicitly authorizes submission for the server-rendered integration may create work. Recheck the gate under the approval locks. Earlier reservations, old local forms and request replays never gain submission authority.
- Commit one dispatch row per approved reservation in the reservation transaction. Freeze integration, certified provider transaction and ZAR amount. Derive the reference from the reservation UUID. The first committed claim alone permits a POST outside the transaction. A crash before or after the POST permits lookup only. The independent Oban sweep takes at most ten due rows per minute, with delays doubling from one minute and ten claims maximum per row.
- Use the adapter's exact GET by reference without requiring a webhook. Require a single Test Mode result for the frozen integration, transaction, reference, amount and currency. Pin the first verified refund ID even on pending status. A conflicting ID or one already assigned to a different reservation on the integration cannot settle. Missing, ambiguous and nonterminal observations keep funds reserved. Escalate exhausted claims for manual review.
- Under the same order and intent locks, a verified `processed` result records a unique negative adjustment on the dispatch row. A verified `failed` records zero and releases the reservation. Commit the terminal state, UTC time and audit together. Neither terminal state can be overwritten. No manual release or resubmission command exists.
- A [physical](checkout_interlocks.md#44-linked-physical-replacement), digital-only or [subscription-only replacement](checkout_interlocks.md#47-subscription-only-replacement-allocation) requires the entire locked balance. Allocated funds cannot enter the late refund ledger. Other charges remain independently refundable. Any pending reservation or settled partial refund prevents funding the original terms with that charge. No top-ups. After allocation, use the [replacement request rules](#33-paid-linked-replacements).
- Regression gates cover authorization, step-up, eligibility, replay, distinct charges, stale balances, audit and competing connections in the checkout intent tests, plus staff queue submission in the cart checkout LiveView tests.

## 12) Drift protocol (MUST)
If refund semantics change:
- update this doc
- update test gates
- then update implementation

No doc update = no behavior change.
