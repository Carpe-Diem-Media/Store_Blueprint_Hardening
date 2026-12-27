# Governance: Checkout Interlocks & Replay Safety (Authoritative)
Checkout is a replay minefield: double-clicks, refreshes, provider retries, duplicate redirects, and webhook replays.
This document pins the interlocks so the system cannot double-charge or double-create orders.

## 1) Core principles (MUST)
1) An Order MUST be created exactly once per checkout attempt.
2) A PaymentIntent MUST be created/attached deterministically and idempotently.
3) “Paid” side effects MUST be applied exactly once (inventory consume, emails, fulfillment).
4) Redirect/callback handlers MUST be enqueue-only (side effects in workers).

## 2) Canonical linking model (MUST)
- Orders.Order is the durable record of “what was bought”.
- Payments.PaymentIntent represents the “attempt group” for paying that order.
- Payments.PaymentAttempt represents a provider attempt (optional but recommended).

Constraints (MUST):
- Order has 0..N payment_intents (but only ONE active submitted at a time).
- PaymentIntent belongs to exactly one order.

## 3) Idempotency keys (MUST)
### 3.1 Begin checkout (cart -> order)
When creating an order from cart/session:
- checkout_key MUST be stable for the checkout attempt.
Canonical:
- `checkout_key = "ck:" <> base32(sha256(canonical_checkout_payload))`

cart_fingerprint MUST be deterministic:
- product/variant UUIDs normalized to raw16 and sorted (binary sort)
- quantities included
- currency included
- explicit as_of included
- pricing contract/version pin included
- tax/shipping deterministic input set (or explicit digest) included
- hash the canonical byte representation (sha256)

DB uniqueness (MUST):
- unique index on `orders.checkout_key`

Behavior (MUST):
- If an order with checkout_key already exists in pending_payment, return it (NOOP), do not create a new one.

### 3.2 PaymentIntent create/attach
payment_intent_key MUST be stable:
- `payment_intent_key = "pi:" <> base32(sha256("order:<order_id>|amount:<grand_total_minor>|currency:<currency>|provider:<provider>"))`

DB uniqueness (MUST):
- unique index on `payment_intents.payment_intent_key`
- partial unique index on `payment_intents(order_id)` for in-flight states (`submitted`, `requires_action`)

Behavior (MUST):
- If PaymentIntent with key exists, return it (NOOP).
- Only one PaymentIntent may be in submitted state per order at a time:
  - additional attempts must either reuse the same intent (provider-dependent) or create a new intent after failing/cancelling the previous one.

### 3.3 Renewal collection identity exception

For each renewal collection, the typed Payments path uses:

```text
payment_intent_key = "renewal-collection:<collection_attempt_id>"
```

The durable collection record is created first. Replays of that collection reuse the same PaymentIntent and key. A later collection may use a new key only after the prior collection has verified terminal financial non-success and current dunning policy permits another collection. The occurrence `renewal_key` remains metadata and does not replace the collection key.

The current PaymentIntent resource and indexes permit distinct keys for terminal history on one Order. Existing preflight checks continue to reject a conflicting `submitted`, `requires_action`, or `succeeded` intent. This exception needs no PaymentIntent schema migration or new Payments resource. Generic checkout continues to use the deterministic Order/amount/currency/provider key above.

The collection must durably link the exact PaymentIntent. The existing `PaymentApplication` continues to apply the Order once and record the exact PaymentIntent used for the successful application. Renewal-specific collection validation and exact reservation-generation selection belong in the bounded payment/Subscription/Orders orchestration. Generic PaymentApplication does not gain Subscription rules. See [the SBH-10-04 cross-domain authority amendment](sbh_10_04_cross_domain_authority_amendment.md).

Before physical renewal success reaches reservation consumption, the renewal path must prove the exact local PaymentIntent-to-collection relationship and the exact expected active reservation-key set. It then uses the exact-key Orders consume operation within the paid-Order transaction. If an order-level PaymentApplication already exists, the renewal path verifies that its `payment_intent_id` matches the successful intent before treating the result as a replay. This validation stays outside generic checkout semantics.

The current generic payment-success path consumes reservations by Order. A renewal success path must not invoke that order-wide consume operation. Payments uses a renewal-specific paid transaction that preserves the PaymentApplication apply-once insert and exact-intent replay check while consuming only the validated collection's exact reservation keys through Orders. Virtual renewals skip reservation consumption. Generic checkout continues to use its current order-wide path.

## 4) State interlocks (MUST)
### 4.1 Order state transition to paid
Order transitions to paid only when:
- a verified provider event indicates payment success, AND
- PaymentIntent transitions to succeeded (or equivalent)

### 4.2 Replay behavior (MUST)
- Duplicate provider success event: NOOP (do not re-run side effects)
- Duplicate redirect/callback: enqueue-only and NOOP if already processed
- Duplicate begin_checkout: returns existing pending_payment order

### 4.3 Late Paystack Test Mode checkout success

Check the current setup window under the order and intent locks. A certified late success on a pending setup places a review hold. A held order cannot accept another payment, resume a redirect or complete local setup. The stale setup sweep rechecks the locked cutoff and commits expiry provenance with reservation release and cancellation. Cancellation stays final even if verification completes later.

The [review register](../operations/production_runbook.md#late-paystack-checkout-review) requires exact verified evidence. Acknowledging a captured receipt must not create a payment application or dispatch paid effects. Count each intent and provider transaction once. Cancellation without an expiry record does not establish the cause. A [late refund reservation](refund_semantics.md#111-verified-late-paystack-test-mode-checkout-charges) requires proven setup expiry and a cancelled order. Submission and settlement leave the original payment and order untouched. A pending reservation or processed refund blocks a full replacement from that charge. Only verified failure releases the reserved amount.

### 4.4 Linked physical replacement

Only a current admin or super admin with recent trusted step-up proof may confirm the customer's wishes and stock availability. The staff queue requires [replacement password confirmation](step_up.md#late-checkout-physical-replacements). Refund-only proof cannot authorize this command. Bind a server-generated request UUID to the exact eligible charge on the current page. Accept only the two confirmations and the matching request key from the browser. Never infer authority from a posted amount, attempt ID or timestamp. Lock the cancelled original order, then its intent, and recheck authority, committed setup expiry, exact certified Test Mode charge and the [unallocated balance](refund_semantics.md#111-verified-late-paystack-test-mode-checkout-charges). The same actor, request UUID, intent and transaction return the same replacement across recertification. A competing request or another charge cannot replace the same original twice.

Copy the finalized owner, lines, adjustments, tax and delivery terms to a new order with its own reference and no checkout key. Exclude digital, membership and subscription purchases. Reserve fresh stock, record the canonical payment application for the replacement against the original intent, consume the new reservations and mark only the replacement paid. Commit the allocation, both confirmations, actor, timestamp, certification, application, audit and paid handoffs together. Any failure rolls back all of them. Invalidate stock and dispatch receipt and fulfillment work after commit. Never reopen the original reservations, move the intent, initiate a debit or infer allocation from a receipt replay.

### 4.5 Late subscription authorization evidence

Cancellation preserves the encrypted original payer snapshot. Only explicit Test Mode preparation may bind a reusable authorization to an intact, certified late subscription charge. Verify the exact original owner, intent, transaction, checkout reference, ZAR amount and payer. Use the purchased effective or retired revisions, including their price and cadence. Never select the newest revision or card.

The staff queue may offer preparation only for subscription-only orders within §4.7. Require an explicit action on the selected payment and current replacement password proof. Resolve the original owner and intent from the certified attempt on the server. Listing, filtering and opening the queue must never prepare evidence.

Verify outside the transaction. Recheck the authenticated staff session, role, proof and order eligibility before persisting evidence under lock. Lock the original order then its intent and recheck expiry, cancellation, certification, balance, allocation and terms. Acquire the owner binding gate then the global method gate. A first purchase may have no stored identity. An existing identity must be active and belong to the same owner. Encrypt the authorization separately for this owner, intent and transaction. Repeated certification reuses the same evidence. Never overwrite conflicting evidence.

Preparation creates no reusable payment method or authority to charge. It neither reserves funds nor records consent. A subscription replacement must recheck eligibility under locks and require explicit recurring consent and an agreed start date before allocation. Keep the physical action closed to subscriptions.

### 4.6 Recurring consent for a replacement

Only a current admin or super admin with recent replacement authority may record the original owner's agreement. Require explicit confirmation of customer wishes, availability, recurring consent and the start instant for each purchased subscription line. Bind the agreement to the owner, the [exact prepared charge](#45-late-subscription-authorization-evidence), original line, purchased revision, recurring unit price, quantity, currency, cadence and billing timezone. Preserve the purchased revision when it retires. Record the UTC start and confirmation time. Reject a new start before confirmation or at or beyond a fixed term end.

Lock the original order and intent, verify the intact charge and stored evidence, acquire the owner and method gates and recheck current staff authority. Never fetch credentials from the provider during consent. Write the agreement and staff audit atomically. Keep provider identifiers and credentials out of audit metadata.

The queue presents purchased terms, the billing timezone and the current agreed start. Warn when the current agreement belongs to another payment. Accept only the server-issued form key, four explicit confirmations and the UTC start from the browser. Keep identity, binding, purchased terms and predecessor on the server. Reject stale forms and require a new review. Recording or revising consent must never allocate the charge.

Each line has one initial agreement across all charges. A revised agreement needs a fresh request ID and must explicitly name its current predecessor. Retain both records. Repeating the current request with the same actor and terms returns the original receipt after eligibility checks. Reject changed requests and superseded records.

Consent creates no entitlement, payment, stock hold, subscription or instruction to charge. Allocation must name and revalidate current agreements for every subscription line against the same funding charge under lock. Check the agreed start, method, available funds, customer wishes and stock again. A historical receipt alone cannot authorize allocation.

### 4.7 Subscription-only replacement allocation

The admin command accepts only finalized subscription-only orders with no shipping adjustment, standalone membership purchase or digital line. Ordinary fulfillment includes every nondigital line in a shipment, so mixed orders remain ineligible. The physical web action cannot invoke this command.

The staff queue offers final approval only after every line has a current agreement for the selected payment with a start that has not passed. Show the original reference, amount, observation time, saved terms, UTC starts, stock and access effects and renewal limitations. Bind the exact attempt, owner, binding and complete displayed agreement set to a new server-held request key. Rotate it on preparation and every revision. Accept only the matching key and separate final confirmations of customer wishes and availability. Never infer approval from per-line consent or silently substitute newer agreements.

Use the physical replacement lock order, step-up, confirmations, full balance, stock, application and audit rules. Before acquiring method gates or spending stock, serialize [membership admission](subscription_scheduling_terms.md#membership-admission-before-activation) with ordinary checkout. Check the frozen entitlement tier even when the line has no standalone membership offer. Revalidate the exact owner, charge, encrypted binding and method under the same gates as consent. Copy the frozen lines and revisions. After inventory waits, recheck staff authority and require the exact set of current agreements for that binding, one per original line. Each start must still be at or after the decision time. Roll back the entire replacement on any mismatch. Replay requires the same actor, request, transaction, owner, binding and consent set. A replay returns the existing order without rescheduling it.

Commit one late_subscription_starts row per line with the allocation, consent, original and replacement lines and agreed UTC instant. Only the receipt enters paid handoffs. Recovery replays those recorded handoffs. Allocation alone grants no access and queues no shipment or renewal. The [first-period activation worker](subscription_scheduling_terms.md#replacement-first-period) must revalidate each individual schedule when due. Never use ordinary same-order activation for the original intent.

### 4.8 Digital-only replacement approval

Use the staff-approved assets and limits. Pause on changes. Only signed-in, finalized, billing-only orders with one-time digital lines qualify. Apply the authority, exact charge, balance, cancellation and single-allocation rules in §4.4. Exclude mixed, membership and subscription purchases. In Late payment review, require replacement-scoped password confirmation. Keep the exact payment attempt, approval and fresh request key together in LiveView state. Accept only the matching key and explicit customer, availability and content confirmations. Opening the queue or reviewing files cannot allocate funds. Discard stale reviews on refresh or a new selection.

1. A stepped-up admin or super admin reviews the eligible downloads for every frozen line. Resolve active product and variant links with ordinary precedence. Bind the actor, request, payment attempt, original reference, amount, currency, line number, variant, quantity and title to the review. Include each asset’s ID, key, title, content type, size, identity fingerprint and effective expiry days and download cap, including defaults. Keep the review server-side. Review alone has no paid effects.
2. Require the exact reviewed snapshot and explicit customer and availability confirmations. Under the order and intent locks, lock catalog targets, links and assets, then compare the entire current review. Reject drift. Save the approval on the allocation with the copied commercial terms, paid application, audit, receipt handoff and unique grant job in one transaction. No shipping, inventory or new payment. Exact replay returns the linked order without reissuing. Changed approval requires a new review before allocation and cannot overwrite a committed decision.
3. Before issuing or retrying, compare the whole resolved plan against the allocation under the replacement order and catalog locks. Pause on any missing, changed or additional download or changed effective limit. Apply [refund exclusions](refund_semantics.md#33-paid-linked-replacements) before writing ordinary owner-bound DownloadGrants. Expiry runs from issuance. Never reset counters, expiry or revocation on replay.
4. Check the plan before signing. Generate the URL for that grant and line and validate its redirect outside any transaction. Before releasing it, lock the paid replacement, catalog and grant in that order. Recheck the owner, unchanged approval, current asset, effective cap, status and expiry. Return the URL only after independent commit.
5. Each successful authorization of a capped replacement link consumes one unique grant slot in `replacement_download_issuances`. Never store the URL. A failed signature, rejected redirect or denied authorization consumes no slot. A committed issuance counts even if the response is lost. Grant replay cannot reset slots. Leave ordinary downloads and the worker-owned `download_count` unchanged. Store cannot observe completed transfers or prevent reuse of a signed URL within its TTL.

The fingerprint covers the storage provider, bucket, object key and recorded checksum when present. This evidence establishes the approved metadata only. Checkout did not snapshot historical files and Store cannot detect a byte overwrite with unchanged metadata. Follow [restoration procedures](../operations/production_runbook.md#digital-replacement-review) on discrepancies.

## 5) Side effects exactly-once (MUST)
All “paid” side effects must be guarded by a durable idempotency record:
- inventory reservation consume
- email receipt send
- fulfillment creation

Approach (MUST):
- Create `Orders.PaymentApplication` record with unique `application_key` per order paid transition.
- Worker inserts `PaymentApplication` first:
  - insert winner applies side effects
  - replay sees existing row and NOOPs

## 6) Error semantics (MUST)
- CHECKOUT_DUPLICATE: duplicate begin_checkout detected (returns existing order)
- PAYMENT_INTENT_DUPLICATE: duplicate intent creation (returns existing intent)
- PAYMENT_ALREADY_SUCCEEDED: attempting to create new intent after success
- FORBIDDEN / UNAUTHORIZED: auth failures
- STALE_RECORD: optimistic lock hit

## 7) Test gates (MUST)
1) begin_checkout idempotency:
   - same checkout_key => same order returned
2) payment_intent idempotency:
   - same payment_intent_key => same intent returned
3) paid side effects exactly-once:
   - duplicate success webhook => side effects happen once
4) redirect/callback enqueue-only:
   - controller does not call provider or mutate order/payment directly

## 8) Drift protocol (MUST)
Any change to keys/interlocks requires:
- doc update
- test update
- implementation update
No doc update = no change.
