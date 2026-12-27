# Production Runbook

## Purpose
- Define the Phase 28 operator contract for go-live, rollback, and incident handling.
- Use release commands only. Do not assume `mix` exists on a production host.

## Release Commands
- Preflight:
  - `bin/store eval "Store.Release.preflight()"`
- Restore audit:
  - `bin/store eval "Store.Release.restore_audit()"`
- For a new installation or an upgrade from before digital checkout (migration `20261125182533`), keep traffic paused and follow the [owner migration and grant procedure](../deployment/allocation-runtime-acl.md#staging-and-fail-closed-preflight). Run `bin/store eval "Store.Release.migrate_allocation_foundation()"` again after the approved grants. Require a successful postflight before resuming traffic.
- For subsequent migrations, run `bin/store eval "Store.Release.migrate_all()"`. A pending checkout migration or missing checkout permissions on either login requires the owner procedure.

## Go-Live Checklist
- Verify required-always production env vars are present:
  - `DATABASE_URL`
  - `SECRET_KEY_BASE`
  - `SENTRY_DSN`
  - `STORE_TOKEN_SIGNING_SECRET`
  - `STORE_GOOGLE_CLIENT_ID`
  - `STORE_GOOGLE_CLIENT_SECRET`
  - `STORE_GOOGLE_REDIRECT_URI_BASE`
  - `STORE_QUOTE_HASH_SECRET`
- Verify optional vars (runtime defaults exist unless overridden intentionally):
  - `PHX_HOST` (default `example.com`)
  - `PORT` (default `4000`)
  - `STORE_DB_POOL_MODE` (default `session`; set `transaction` when using PgBouncer transaction pooling)
  - `STORE_WEBHOOK_RETENTION_DAYS` (default `30`)
  - `STORE_WEBHOOK_RATE_LIMIT_LIMIT` (default `120`)
  - `STORE_WEBHOOK_RATE_LIMIT_WINDOW_SECONDS` (default `60`)
  - `STORE_ADMIN_RATE_LIMIT_LIMIT` (default `300`)
  - `STORE_ADMIN_RATE_LIMIT_WINDOW_SECONDS` (default `60`)
  - `STORE_TRUSTED_PROXY_PROXIES` only if overriding compile-time trusted proxy defaults
- Verify conditional vars based on deployment mode:
  - `STORE_STRIPE_SECRET_KEY`, `STORE_STRIPE_PUBLISHABLE_KEY`, `STORE_STRIPE_WEBHOOK_SECRET` only when `STORE_PAYMENTS_ENABLED_PROVIDERS` includes `stripe`
  - `RELEASE_COOKIE` only when clustering/distribution is enabled (`DNS_CLUSTER_QUERY` set and multi-node distribution expected)
  - `DNS_CLUSTER_QUERY` must be set explicitly when clustering is enabled
- Run preflight from the release:
  - `bin/store eval "Store.Release.preflight()"`
- Complete the applicable migration procedure above before switching traffic. Railway is not a deployment target; no platform migration hook is supplied.
- Do not run migrations manually after traffic has already shifted to the new web containers.
- Confirm health endpoints:
  - `GET /health/live`
  - `GET /health/ready`
- Run smoke flow:
  - browse product
  - add to cart
  - create checkout
  - complete payment
  - verify webhook receipt created
  - verify receipt email sent
  - for digital goods, verify signed URL issuance

## Edge and WAF Requirements
- Trust Cloudflare as a proxy only after the origin rewrites `conn.remote_ip` from `CF-Connecting-IP` / forwarded headers.
- Keep the trusted proxy CIDR list aligned with Cloudflare's published ranges if `STORE_TRUSTED_PROXY_PROXIES` is overridden.
- Do not point the waiting room or app-level rate limits at raw Cloudflare edge IPs.
- Keep Stripe signature verification enabled at the app boundary.
- Also allow Stripe webhook traffic at the edge or reverse proxy using Stripe’s published IP list:
  - [Stripe IP addresses](https://docs.stripe.com/ips)
- Re-check the published Stripe ranges during go-live and whenever firewall rules change.
- Do not rely on IP allowlisting as the only control; signature verification remains mandatory.

## Clustering and CDN
- Set `DNS_CLUSTER_QUERY` explicitly to the service discovery domain when clustering is enabled.
- `rel/env.sh.eex` sets named distribution and IPv6 transport; keep `RELEASE_COOKIE` consistent across replicas.
- After autoscaling, verify that PubSub-sensitive flows propagate across nodes:
  - checkout/order state changes
  - catalog/shipping cache invalidations
- Cloudflare should cache digested static assets aggressively.
- Cloudflare must not cache cart, checkout, order, waiting-room, or authenticated account pages.

## Rollback
- If the release is unhealthy, roll back application code first.
- Do not attempt to reverse already-authorized or already-settled payments from the app rollback path.
- Keep webhook endpoints available during rollback so provider events still land.
- After rollback:
  - rerun `GET /health/ready`
  - inspect webhook backlog
  - inspect email outbox backlog
  - reconcile paid orders that arrived during the transition window

### Interrupted verification-index operations

The JC-248 verification-index migration uses concurrent index creation and removal. If creation or rollback is interrupted, inspect both named indexes and their PostgreSQL validity state before taking action.

Inspect the applied `schema_migrations` history when selecting a rollback. Ecto's one-step rollback selects the highest applied version. The index migration is version `20261108015000`, after its parent's setup-generation migration. Availability tests invoke this version explicitly, and a separate staged test verifies its rollback order relative to that parent. Later migrations have their own rollback steps.

```sql
SELECT table_class.relname AS table_name,
       index_class.relname AS index_name,
       index_state.indisvalid,
       index_state.indisready
FROM pg_index AS index_state
JOIN pg_class AS index_class ON index_class.oid = index_state.indexrelid
JOIN pg_namespace AS namespace ON namespace.oid = index_class.relnamespace
JOIN pg_class AS table_class ON table_class.oid = index_state.indrelid
WHERE namespace.nspname = 'public' AND index_class.relname IN (
  'access_effects_applied_verification_index',
  'entitlement_grants_active_subscription_source_index'
)
ORDER BY index_class.relname;
```

When completing rollback, absent indexes are the intended state. When restoring verification, both indexes must exist and be valid and ready. Rebuild a missing index. If either exists with `indisvalid = false` or `indisready = false`, rerunning the migration does not repair it. Under the authorized recovery procedure, drop the affected invalid index concurrently and rebuild its original definition. Run only the affected index's statements below, each outside a transaction:

```sql
DROP INDEX CONCURRENTLY IF EXISTS public.access_effects_applied_verification_index;
CREATE INDEX CONCURRENTLY access_effects_applied_verification_index
  ON public.access_effects (inserted_at, id)
  WHERE status = 'applied';

DROP INDEX CONCURRENTLY IF EXISTS public.entitlement_grants_active_subscription_source_index;
CREATE INDEX CONCURRENTLY entitlement_grants_active_subscription_source_index
  ON public.entitlement_grants (source_id, id)
  WHERE source_kind = 'subscription' AND status = 'active';
```

Recheck `pg_index.indisvalid` and `pg_index.indisready` for both indexes after recovery. Do not run these commands as part of routine rollback without explicit operational authorization.

### Pending access-repair delivery

The later JC-248 migration `20261108015229` stores post-commit repair delivery obligations separately from APPLIED AccessEffects. Periodic access-effect recovery retries pending generations even when grants already match. Completion records successful sender-local cache invalidation and PubSub publication for every stored recipient. It does not prove receiving-node delivery or cache eviction.

Before a schema rollback, inspect the pending count:

```sql
SELECT count(*) AS pending_repair_deliveries
FROM public.access_repair_deliveries
WHERE delivered_generation < generation;
```

The migration refuses rollback while any generation remains pending. Its transactional table lock also prevents a new request from committing between the check and the drop. Restore the failing cache or publication service and run the existing access-effect recovery worker with compatible application code. Recheck the count after recovery. Do not delete obligations, fabricate acknowledgements, or alter APPLIED effects to bypass the fence. Application rollback can retain this table for later recovery; table removal discards completed operational records only after the pending check succeeds.

## Incident Response
- Webhook failures:
  - inspect `webhook_receipts` backlog and failed rows
  - verify edge/WAF rules did not block provider traffic
  - verify `STORE_STRIPE_WEBHOOK_SECRET` and endpoint configuration match
- Renewal failures:
  - inspect renewal backlog telemetry
  - confirm stored payment references exist
  - inspect authentication-required emails for action URLs
- Email failures:
  - inspect `email_outboxes` pending and failed counts
  - confirm provider credentials and retry queues

## Observability Notes
- Ignore these noisy exception classes in Sentry:
  - `Phoenix.Router.NoRouteError`
  - `Ecto.NoResultsError`
- Use `request_id`, `order_ref`, `provider_event_id`, `error_code`, `oban_job_id`, and `worker` metadata when correlating incidents.

## Paid downloads awaiting asset restoration

Investigate a `Paid download awaiting asset restoration` warning immediately. On the second attempt with a missing asset, the original Oban job starts hourly checks. This leaves retries available for transient failures. Find open cases with this read-only query.

```sql
SELECT id, args->>'order_id' AS order_id, scheduled_at
FROM oban_jobs
WHERE worker = 'Store.Digital.Workers.IssueGrantsForPaidOrderWorker'
  AND state IN ('scheduled', 'available', 'executing', 'retryable', 'discarded')
  AND meta ? 'snoozed';
```

Compare the paid line to its product and variant links. Verify the file is correct and safe to distribute before setting its status to active in Admin → Digital Assets. Restore the correct link if missing. Check completed refunds before restoring access. A line excluded by the refund policy must remain without an active grant. For a discarded job, resolve the underlying failure and retry the original job with `Oban.retry_job(job_id)` before pruning. Confirm the buyer receives exactly the eligible downloads. Never initiate another payment. If delivery is impossible, escalate the order for customer contact and refund review. Keep the case open until delivery or financial resolution is confirmed.

## Digital replacement review

1. In **Late payment review**, filter by the original order reference. Choose **Confirm for replacements** and enter your password. Only an admin or super admin can approve. Refund confirmation does not unlock replacements.
2. Choose **Review downloads** for the exact Test Mode payment. Match the order reference, amount and observation time. Check each purchased item and quantity. Use each catalog key in Digital Assets to verify the correct file, type, size and availability. Verify content independently if uncertain. Checkout did not preserve historical file bytes.
3. Confirm the customer’s wishes, file availability and correct content and limits. Expiry runs from grant issuance. Choose **Create paid digital replacement** only when all three checks pass. This queues delivery to the original owner using the existing payment. The original stays cancelled. Never ask for a new checkout.
4. If approval pauses, check the latest balance and access. Open a fresh review, recheck all files and limits and reconfirm any change with the customer. If another operator already created a replacement, use its reference and check delivery instead of submitting again.

For capped replacement grants, each successful signed-link authorization uses a slot. Check receipts in `replacement_download_issuances` by grant ID, including when the response was lost. Do not issue a link to test availability or reset receipts. The worker’s download counter does not measure these authorizations. Store cannot confirm a completed file transfer or stop reuse within the signed URL lifetime.

For a paused replacement, compare the allocation’s approved lines with the current asset records, links and effective defaults. Check refunds first. Restore the exact approved plan only when verified safe. Never substitute a new file, edit the approval, reset a grant or broaden a shared default to clear a pause. The original job checks again hourly after its second failed attempt. Existing grants require a fresh signing request after restoration. Expiry starts on issuance and continues during a pause. If restoration is unsafe or impossible, escalate for customer contact and replacement refund review.

## Verified webhook recovery

Every minute the ops queue checks up to 50 stale processing jobs and then up to
50 due verified receipts, oldest deadline first. The system entrypoint caps each
batch at 100. Executions older than 15 minutes return to the retry queue with
their attempt count intact. A job at its limit is discarded. Active jobs,
including suspended jobs, prevent another dispatch for that receipt.

A matching signed redelivery can repair a missing job immediately. The sweep
waits 1, 2, 4, 8 and 16 minutes after successive dispatch attempts, including
rejected inserts. A receipt with no active job after five attempts, or with
purged evidence, moves to manual investigation. HTTP acknowledgement alone
does not establish payment or receipt completion.

Use this read-only query to find unresolved receipts without exposing payloads.

```sql
SELECT id, provider, processing_status, error_code, recovery_attempts,
       recovery_due_at, recovery_exhausted_at, evidence_purged_at
FROM webhook_receipts
WHERE verification_status = 'verified'
  AND processing_status IN ('new', 'processing', 'failed')
ORDER BY recovery_exhausted_at NULLS LAST, recovery_due_at, id
LIMIT 100;
```

For `NOT_FOUND`, check for a delayed payment intent or refund. For
`PAYMENT_OUTCOME_UNRESOLVED`, reconcile the original provider reference with
the stored evidence and payment application. Escalate exhausted receipts to
payments operations with the receipt ID. Preserve the original hash and
verification record. Never resubmit a collection, restore purged payloads,
or mark a receipt processed based on redelivery. Track missing fulfillment,
activation or receipt email after payment separately under JC-365.

### Late Paystack checkout review

Open **Late Payment Review** from Account or go to `/admin/late-checkouts`. Admins and super admins can also use the Admin Console. Support can open the queue without gaining access to the console. Each read checks current roles. Filter by the original order reference and use **Next page** for older records. Each page lists up to 25 charges with the amount, UTC observation time and reason. Refresh or clear the filter to return to the newest entries.

Before deployment, set `STORE_COMMS_SUPPORT_EMAIL` to a monitored support mailbox and verify the contact link. The local and example defaults are placeholders. Checkout and order detail show the original reference and support address. A verified charge prompts the customer to avoid paying again. A cancellation alone prompts them to contact support if charged or unsure.

For a linked replacement, ask the customer to sign in with the account that placed the original order. The original stays cancelled. Its detail and checkout link to the replacement, which links back by order reference. A cart token alone cannot show these links. The replacement uses the original payment and requires no new checkout. Check the replacement timeline for shipment information. Read refunds on that order separately from any additional payments still under review on the original.

For exact transaction identification use the authorized Store console with the authenticated staff actor. No provider access is needed.

```elixir
alias Store.Payments.{Facade, Queries.LateCheckoutQuery}
query = %LateCheckoutQuery{limit: 25}
{:ok, rows} = Facade.list_late_paystack_checkouts_for_admin(actor, query)
```

For a single customer case, set `order_ref` to the original Store order reference. For the next page set `before_id` to the last row's `"payment_attempt_id"` and keep the same filter. Stop at an empty page. The maximum page size is 50. Revisit the first page for new cases.

1. Match the order, intent, reference, transaction ID, ZAR minor units and observation time. Check each distinct transaction separately. Repeated verification of one transaction is one case. Keep identifiers in the authorized case record.
2. `deadline_reached` means payment verification crossed the setup window. Leave cancellation and reservation release to the sweep. `setup_expired` confirms that the sweep committed cancellation. `cancellation_unconfirmed` includes ordinary cancellations and older orders without provenance. Investigate the cause separately and never assume expiry. Missing or mismatched evidence is not proof of payment or nonpayment.
3. Match the customer notice to verified settlements. A partial refund leaves the remaining balance under review. Report a full refund only when processed refunds cover every verified charge separately. A new charge can reopen review. Remind the customer to avoid paying again. For unresolved balances, confirm their wishes and stock availability. Escalate to the payments owner with the original order and exact charge. Keep the original cancelled. Use only the explicit actions below. Never dispatch manually, grant access or start a subscription from the register. Follow the [approved resolution boundaries](../payments/paystack-integration.md#late-checkout-decisions-jc-284-oq-004-item-10). Only the explicitly approved Test Mode flow below can submit a late refund.

**Replace a physical order.** Admins and super admins can select **Confirm for replacements** with their current password. This opens a 15-minute approval window for this login. Refund confirmation is separate. Reapply the order filter and match the exact charge by original reference, ZAR amount and UTC observation time. Stop and escalate if the match is ambiguous.

Open **Replace physical order** on the intact charge. Confirm that the customer wants the original items and delivery terms and that all stock is available. **Create paid replacement** consumes stock and starts fulfillment using that payment. The original remains cancelled. Share the new reference with the customer. No new checkout or debit is necessary.

If access, stock or the balance changes, reload and review the case before proceeding. After an interrupted submission check for an existing replacement first. Never use another charge to create a second order. Digital, standalone membership and subscription orders cannot use the physical action. Support can review records only.

**Reserve a refund.** An admin or super admin can enter their current account password under **Confirm your password** in Late Payment Review. Confirmation returns to the queue and enables reservation forms for 15 minutes. Reapply the original reference filter and check the charge again. Confirmation alone does not reserve or send money.

If the account has no password, refer the case to another authorized administrator. After five attempts in a minute, wait one minute before retrying. If confirmation repeatedly expires, check whether the browser and LiveView are reaching different application instances. A restart or instance change requires fresh confirmation. Sign out to revoke access from open tabs on this login.

Use **Reserve refund** only on a confirmed expired checkout. Support stays read-only. Match the exact charge by original reference and UTC observation time against the authorized case record. If ambiguous, stop and escalate. Enter the full available balance or a smaller positive amount in ZAR cents. Give a reason without personal or card details. Confirm customer contact, their refund request and the exact amount before submitting. If access or the balance changes, reload and review the case again.

**Local only** creates a reservation without provider work. It can never be promoted, including by replay or by later enabling dispatch. When the queue offers **Approve Test Mode submission**, check the exact charge again and explicitly authorize Store to submit and verify the amount. A new submission requires the separate `:paystack_late_refund_test_mode` application flag, the existing `:paystack_refund_test_mode` adapter flag, the matching positive `:paystack_refund_integration_id`, enabled Paystack and restricted Test Mode credentials. The late flag defaults off. This procedure authorizes no change to those controls and no provider operation.

Refresh the queue after submission. **Settled** counts only verified processed amounts. **Applied to replacement** identifies money already used for a replacement order. **Outstanding** is the original charge less verified refunds and that allocation. Do not refund allocated funds from this queue or count them as settled refunds. **Reserved** includes local and pending approvals. **Available** excludes reservations. Verified failure releases its reservation once. Never combine charges, use a reserved or partially refunded charge for a full replacement, or report a pending amount as refunded.

The separate late refund sweep checks up to ten due approvals per minute. One committed claim allows one POST. Every later claim looks up the same reference even if Store stopped before sending the POST. After ten claims, unresolved amounts remain reserved for **Manual review**. A gate change or integration mismatch pauses work. To investigate a specific original order, use the authorized read-only database console with its reference as `$1`.

```sql
SELECT r.id, r.amount_minor, d.status, d.attempts, d.next_attempt_at,
       d.integration_id, d.transaction_id, d.provider_refund_id,
       'refund-' || replace(r.id::text, '-', '') AS reference,
       d.adjustment_minor, d.completed_at
FROM late_refund_reservations r
JOIN late_refund_dispatches d ON d.reservation_id = r.id
JOIN orders o ON o.id = r.order_id
WHERE o.order_ref = $1
ORDER BY r.id DESC LIMIT 50;
```

Escalate exhausted, delayed or conflicting cases to the payments owner with the original order and reservation references. Keep provider identifiers in the authorized record. Never reset attempts, manually release funds or submit again to resolve uncertainty. The cancelled order remains final. The following paid-order procedure does not apply to late charges.

### Subscription consent

In Test Mode, an admin or super admin can use **Confirm for replacements** in Late Payment Review. Reapply the order filter. Match the original reference, amount and UTC observation time. If several payments could match, stop and escalate. Support and refund-only sessions cannot prepare or record consent.

1. Select **Prepare subscription** on the intact payment. This can request verification. If verification fails, check access and the latest balance. Never substitute another charge or card.
2. For each line, read the purchased item, revision, quantity, recurring unit price, cadence, billing timezone and term to the customer. Confirm availability and agree on the exact start. Enter the start in **UTC**, converting from the customer's time zone first. Check all four confirmations and choose **Record consent**.
3. Check the saved start for every line. **Revise consent** supersedes the current agreement, even if it belongs to another payment. Reconfirm the terms and start before revising. If the page is stale or the session expires, reopen the queue and prepare again to see the current agreement.

The original remains cancelled. Consent does not reserve the payment or stock, create a replacement, grant access or initiate billing.

### Approve a subscription replacement

After every line has a saved future start on the same payment, review **Approve subscription replacement**. Check the original reference, full amount and observation time. Read back each saved item, quantity, recurring terms and UTC start. Unsaved changes do not apply. Save revisions first and review the updated summary.

Confirm the customer still wants the whole replacement and recheck stock for every quantity. Check both final confirmations and select **Create paid subscription replacement**. The original stays cancelled. Store applies the existing payment, consumes stock, sends a receipt and schedules activation. Give the owner the linked replacement reference. No new checkout, debit or shipment is required.

Access cannot begin before each agreed start. The payment funds only the first period. Fixed terms have no automatic renewal. Unchanged plans that run until cancellation require both Test Mode billing and replacement renewals at activation and collection. Replacement renewals default off. Enabling them later does not fill a missing renewal date. Check [scheduled starts](#replacement-start-review) before promising access or future billing.

If approval fails or the response is interrupted, reload the original reference and check for an existing replacement first. Reconfirm expired starts, review changed agreements and resolve any stock or payment conflict before trying again. Never switch charges to bypass an unavailable balance.

### Subscription replacement refund requests

Use the paid replacement order and the original intent from its payment application. An admin or super admin needs recent ordinary refund step-up. Check the allocated transaction and remaining balance before recording a full or partial request. Reuse the request key on retry. A requested amount is reserved. Do not report it as refunded, start provider recovery or refund the allocation through Late Payment Review. Escalate execution questions to the payments owner. Recording does not stop activation, access or renewal.

### Paystack Test Mode refund recovery

For a paid physical or digital-only replacement, use the replacement order and its payment application's original intent. Confirm the same owner, cancelled original, setup expiry and exact certified transaction against the allocation. The late review queue cannot refund this allocation. Its password proof applies only to unapplied charges. The ordinary refund requires its own recent admin step-up. With dispatch disabled, a local request reserves the amount and replay cannot submit it.

For a line refund, select lines on the paid replacement. A full refund requires its original paid amount and no selected lines. Use partial scope for a remaining balance. There is no shipping charge. Check grant status after settlement. A partial refund follows the configured revocation policy. A full refund must leave no active grant for that replacement. Never issue access manually to bypass a completed refund.

Match the dispatch transaction to the allocation even if more charges share the checkout reference. Escalate missing or conflicting evidence. After settlement check the replacement's negative adjustment and remaining refundable amount. Only a zero balance closes the replacement. The original stays cancelled and other charges remain separate.

The refund worker checks up to ten due rows per minute per sweep. It reserves
the next attempt before contacting Paystack. Delays double from one minute.
After ten claims automatic polling stops. The following read-only query also
shows work delayed by missing configuration or an integration change.

```sql
SELECT d.refund_id, r.state, d.attempts, d.next_attempt_at,
       d.integration_id, d.transaction_id, d.amount_minor, r.provider_refund_id
FROM paystack_refund_dispatches d JOIN refunds r ON r.id = d.refund_id
WHERE d.completed_at IS NULL
ORDER BY d.next_attempt_at, d.refund_id LIMIT 50;
```

For a submitted refund, preserve its reserved balance. Check the original
Test Mode integration by the reference `refund-` followed by the lowercase
refund UUID without hyphens. Compare the transaction, ZAR amount, refund ID
and status. An empty result can mean the worker stopped before submission
or Paystack has yet to expose the result. Never reset the attempt counter
or submit another refund to resolve uncertainty. Escalate unresolved or
conflicting evidence and exhausted work to the payment owner. For a settled
row check the adjustment, order and relevant access effects before closing
the investigation. No live refund operations are authorized by this procedure.

### Historical refund success without an adjustment

For a known affected refund, identify its original processed receipt using the
refund UUID as `$1`. Run this read-only query against the affected environment.

```sql
SELECT r.id AS receipt_id, f.id AS refund_id, a.provider_event_id
FROM refunds f
JOIN payment_intents p ON p.id = f.payment_intent_id AND p.provider = f.provider
JOIN refund_attempts a ON a.refund_id = f.id AND a.provider = f.provider
JOIN webhook_receipts r ON r.provider = a.provider AND r.provider_event_id = a.provider_event_id
WHERE f.id = $1 AND f.state = 'succeeded' AND a.outcome = 'succeeded'
  AND r.verification_status = 'verified' AND r.processing_status = 'processed'
  AND r.event_type IN ('refund.succeeded', 'charge.refunded')
  AND NOT EXISTS (SELECT 1 FROM refund_adjustments x WHERE x.refund_id = f.id);
```

Confirm the original event against the case record. Escalate missing or
conflicting evidence. Processed receipts are excluded from automatic recovery
and provider redelivery. For an authorized repair, enqueue the original receipt
once from the Store console using its UUID as `receipt_id`.

```elixir
%{"webhook_receipt_id" => receipt_id}
|> Store.Workers.ProcessRefundWebhookReceiptWorker.new()
|> Oban.insert!()
```

Verify one adjustment on the same order and refund, in the original currency,
for the negative requested amount. This replay leaves receipt status, email
and download access unchanged. Never submit a new provider refund to repair
the ledger.

### Replacement start review

Subscription replacement allocation is limited to Test Mode. The minute worker claims up to 25 due lines. An interrupted claim becomes eligible again after five minutes. Check `late_subscription_starts` by the allocation for the case in the authorized database console. Use only the schedule ID, agreed start, activation time, retry time and review reason. Keep customer and provider details out of incident logs.

- `period_elapsed` means the original paid window closed before activation. Escalate for an owner decision. Do not backdate access, change the start or collect a catch-up charge.
- `evidence_unavailable` means the allocation, consent, terms or payment authority could not be verified. Escalate without selecting another card or clearing the marker.
- If activation committed but access is missing, inspect ordinary access-effect recovery for the replacement line. Do not replay checkout. Access expires at the funded boundary unless a verified renewal extends it.
- For a fixed term ending at or before the funded boundary, verify the scheduled cancellation time and the existing cancellation worker. The tier becomes available once the subscription closes. Do not bypass a duplicate membership error while another checkout, scheduled line or open subscription holds that tier.

Replacement billing defaults off. The DEV-only `STORE_PAYSTACK_SANDBOX_REPLACEMENT_RENEWALS=1` setting requires the existing Paystack sandbox checkout, subscription and renewal controls plus the enabled Test Mode adapter. Keep it off outside separately authorized qualification. No production dispatch or automatic backfill is available.

For a newly activated until-canceled line, compare the first due date with the period end calculated from its agreed start and purchased billing zone. A line activated with the switch off or on a fixed term has no renewal date. Leave missing dates unset. Pausing the switch skips fresh submissions without clearing existing dates. For a committed claim, retain the original reference and let verification finish. Never resend a charge. If the target period has elapsed or the contract changed, escalate for review. Do not advance dates or collect missed periods manually.

## Paystack Test Mode renewal exceptions

During sandbox qualification, check the following read-only view after each renewal batch and when investigating an unexpected charge. It matches successful Test Mode verification evidence to a different certified payment for the same renewal. It groups repeated evidence by renewal and provider transaction ID, even when verification arrived before payment application.

```sql
SELECT renewal_attempt_id, payment_application_id, applied_transaction_id,
       collection_attempt_id, payment_intent_id, payment_attempt_id,
       provider_transaction_id, provider_reference, amount_minor, currency
FROM paystack_renewal_excesses
ORDER BY renewal_attempt_id, provider_transaction_id
LIMIT 100;
```

For another page, filter on the last returned pair with
`WHERE (renewal_attempt_id, provider_transaction_id) > ($1::uuid, $2::text)`
before ordering. Restart each sweep from the beginning to catch late evidence.

The application stores its winning certified evidence ID when it commits. A crash before collection settlement cannot change that identity. Before upgrading, drain old payment and renewal workers and keep them stopped until the new code is deployed. The migration fills in a historical winner only when the successful certifications for the applied intent identify a single matching Test Mode transaction. Resume the existing renewal job to recover an interrupted period settlement. Never infer the winning payment from webhook arrival order.

Check for unassigned payments separately. These rows are excluded from the excess report.

```sql
SELECT a.id AS application_id, a.payment_intent_id, r.renewal_attempt_id,
       r.financial_outcome, i.provider_request_reference
FROM payment_applications a
JOIN payment_intents i ON i.id = a.payment_intent_id AND i.order_id = a.order_id
JOIN renewal_collection_attempts r ON r.payment_intent_id = i.id
WHERE i.provider = 'paystack' AND a.renewal_payment_attempt_id IS NULL;
```

For each result, open a settlement case and compare the original reference, amount, currency and transaction IDs with the provider ledger and the intent’s successful certifications. Keep the case open if the winner cannot be established. Do not submit another charge. If the winner is confirmed, obtain approval for a targeted repair. In one transaction lock the exact application, verify the field is still null and set it only to the matching verified-success certification’s payment attempt ID for that intent. Record the evidence and repair in the case. Retry the original renewal through Oban and confirm one payment application, a settled collection and one period extension. Review any remaining excess transactions below.

1. Look up the support case by Test Mode, renewal attempt ID and excess transaction ID. Reuse that case on replay. The view includes historical cases after resolution.
2. Compare both transaction IDs, original reference, settlement status, amount and currency with Paystack. If the provider cannot confirm both payments, keep the case open. A second signed notification alone cannot establish a second payment. Check unresolved webhook receipts separately when reference verification returns a different transaction.
3. Preserve the applied payment, inventory and paid period. Escalate the specific excess transaction for make-whole review. Record the decision and any separately authorized correction reference in the same case. Never refund by order ID alone, submit another charge, extend access again or put authorization codes or payer emails into the case.

The view does not submit refunds or track case closure. It excludes other environments, unmatched amounts, and unverified reports. Investigate those through the receipt and payment evidence paths.

## Paid order handoff recovery

For payments applied after the paid handoff migration, Store records required
fulfillment, initial subscription and receipt work in the payment transaction.
A receipt requires an order user under the existing recipient rules. Digital
grant jobs already commit with payment. Renewal reconciliation retains its
separate collection identity and replay path.

Store attempts each handoff immediately after commit. Every minute the ops
queue picks up to 50 due rows in deadline and ID order. A failed handoff retries
after 1, 2, 4, 8 and 16 minutes. The sixth failure sets `exhausted_at`.
A dispatch timestamp confirms a committed job. Inspect the downstream worker
and its business records separately to confirm fulfillment, activation or
email delivery.

Use this read-only query for overdue or exhausted handoffs.

```sql
SELECT h.id, a.order_id, a.payment_intent_id, h.kind, h.attempts,
       h.next_attempt_at, h.exhausted_at
FROM paid_handoffs h
JOIN payment_applications a ON a.id = h.payment_application_id
WHERE h.dispatched_at IS NULL AND h.next_attempt_at <= timezone('utc', now())
   OR h.exhausted_at IS NOT NULL
ORDER BY h.exhausted_at NULLS LAST, h.next_attempt_at, h.id
LIMIT 100;
```

After fixing an enqueue failure, use
`Store.Payments.PaidHandoffs.recover_for_system(order_id: order_id)` to
process due work for one order. This respects backoff and exhaustion.
Escalate exhausted rows to operations with the handoff ID and the original
payment application. For older payments without handoff rows, compare the
exact payment application with the existing downstream records before any
manual repair. Never collect again or replay a charge to deliver an order.

The same minute sweep checks up to 50 paid-order jobs that have been
executing for more than 15 minutes. It makes the existing job available
again with its original arguments and attempt count. This covers fulfillment,
initial activation, digital grants, paid renewal reconciliation and order
receipts with a dispatched handoff. For those receipts the sweep waits for
both the job and any processing claim to be stale. An earlier Oban retry
snoozes for 15 minutes if the claim is still active. The generic email
reclaimer skips these receipts, even after Oban prunes the job. It continues
to handle older outboxes and other templates. A stale final attempt becomes
discarded. The sweep logs its job ID. Check the worker and order evidence
before retrying a discarded job. A late acknowledgement can follow an
already committed effect. For email, check the outbox and delivery provider
before resending, since provider acceptance can precede the local sent marker.

For an individual order, inspect the handoffs above and check failed jobs
before Oban pruning. Use the order UUID as the query parameter.

```sql
SELECT j.id, j.worker, j.state, j.attempt, j.max_attempts, j.attempted_at
FROM oban_jobs j
WHERE j.state IN ('executing', 'discarded', 'retryable')
  AND (j.args->>'order_id' = $1::text OR j.args->>'email_outbox_id' IN (
    SELECT id::text FROM email_outboxes
    WHERE order_id = $1::text::uuid AND template_kind = 'order_receipt'
  ))
ORDER BY j.id DESC LIMIT 100;
```
