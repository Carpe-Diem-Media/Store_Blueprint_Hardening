-- Only the payment application proves which intent won. Multiple verifications
-- of one transaction are equivalent, but distinct certified charges need review.
WITH winners AS (
  SELECT c.payment_intent_id, (array_agg(e.id ORDER BY e.id))[1] AS evidence_id
  FROM payment_outcome_certifications c
  JOIN payment_attempts e ON e.id = c.payment_attempt_id
    AND e.payment_intent_id = c.payment_intent_id
  JOIN payment_intents i ON i.id = c.payment_intent_id
  JOIN renewal_collection_attempts r ON r.payment_intent_id = i.id
  WHERE c.financial_outcome = 'verified_success'
    AND i.provider = 'paystack' AND r.dispatch_state = 'may_have_been_reached'
  GROUP BY c.payment_intent_id
  HAVING count(DISTINCT e.provider_transaction_id) = 1
    AND bool_and(coalesce(e.provider_transaction_id ~ '^[1-9][0-9]*$'
      AND e.provider = 'paystack' AND e.provider_environment = 'test'
      AND e.provider_reference = i.provider_request_reference
      AND e.amount_minor = i.amount_received_minor AND e.currency = 'ZAR', false))
)
UPDATE payment_applications a SET renewal_payment_attempt_id = w.evidence_id
FROM winners w
WHERE a.payment_intent_id = w.payment_intent_id
  AND a.application_key = 'paid_apply:order:' || a.order_id::text
  AND a.renewal_payment_attempt_id IS NULL
