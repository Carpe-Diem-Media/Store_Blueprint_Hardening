# Governance: Step-up (Authoritative)

## Definition (MUST)
Step-up is a “recent re-authentication” requirement for sensitive operations.

- step_up_window_minutes: 15 (default)
- See `docs/governance/time.md` for internal time-unit rules.

## Proof mechanism (MUST)
- Session claim: `step_up_at_mono_usec` (server-issued monotonic microseconds)
- Set only by an explicit re-auth step (password re-entry; MFA later).
- Claim MUST be issued by trusted server code only (never trusted from client input).

## Enforcement (MUST)
Sensitive operations must refuse unless within window:
- refunds
- payment provider configuration changes
- shipping/tax pricing configuration changes
- payout/bank detail changes (if enabled)

## Error semantics (MUST)
- error code: STEP_UP_REQUIRED
- meta:
  - required_window_minutes
  - step_up_last_at_utc (nullable, display only)

## Late checkout physical replacements

The queue uses a separate CSRF-protected password POST to `/admin/late-checkouts/replacement-step-up`. Both purposes share the admin request limit, account attempt budget, password verification, signed session and login checks below. A replacement confirmation stores only `late_replacement_step_up` for this purpose. Its distinct proof type carries the user, login token ID, application clock ID and monotonic confirmation time in microseconds. Neither proof unlocks the other action or sets a general timestamp.

The same replacement proof authorizes explicit [subscription-only preparation and per-line consent](checkout_interlocks.md#45-late-subscription-authorization-evidence). It grants no general or refund authority. Opening the queue cannot initiate verification. The separate [final subscription approval](checkout_interlocks.md#47-subscription-only-replacement-allocation) rechecks the same replacement proof under lock, including after stock waits. It requires fresh customer and availability confirmations for the whole order.

The [digital-only queue action](checkout_interlocks.md#48-digital-only-replacement-approval) requires the same replacement authority for review and approval. Both recheck after catalog waits. Review alone cannot allocate a charge. The approval form requires confirmation of the customer’s wishes, availability and the reviewed file contents and limits. Support remains read-only.

Bind the proof to the authenticated login on mount. Revalidate the live login, current admin or super admin role, clock and 15-minute window under the original order and intent locks. Only a separate [explicit replacement approval](checkout_interlocks.md#44-linked-physical-replacement) can allocate the charge.

## Late checkout refund approvals

The signed browser session stores a scoped `late_refund_step_up` claim. It contains the authenticated user ID, login token ID, application clock ID and `step_up_at_mono_usec`. Only the late checkout reservation context consumes it. Keep the general session timestamp unchanged so this confirmation grants no authority over other operations.

- The browser sends the current password by CSRF-protected POST to `/admin/late-checkouts/step-up`. Use the account loaded by AshAuthentication and its configured password strategy. Require current admin or super admin membership. Neither a submitted identity nor a submitted timestamp can establish proof. The response always returns to the queue on success.
- Apply the admin request limit and allow five attempts per account per 60-second window. If the account limiter denies the request or fails, refuse confirmation. Accounts without a password cannot use this method.
- Bind proof to the authenticated login on mount. At approval, check the unexpired user token record, role and 15-minute window again under the order and intent locks. Sign-out and login replacement revoke the old session token. Never revoke unrelated logins.
- A new application instance generates a new clock ID. A restart or routing to a different instance requires fresh confirmation. Never compare monotonic timestamps across instances or grant approval from wall time.
- Password confirmation does not create a login or reserve funds. Each reservation requires its own explicit confirmation and passes the [refund interlocks](refund_semantics.md#111-verified-late-paystack-test-mode-checkout-charges).
