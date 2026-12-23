defmodule Store.Repo.Migrations.PaystackRenewalExcesses do
  use Ecto.Migration

  def change do
    execute(
      """
      ALTER TABLE payment_applications ADD COLUMN renewal_payment_attempt_id uuid
        REFERENCES payment_outcome_certifications(payment_attempt_id) ON DELETE RESTRICT
      """,
      "ALTER TABLE payment_applications DROP COLUMN renewal_payment_attempt_id"
    )

    # Dropping the column on rollback also removes the backfill.
    execute(
      File.read!(Path.join(__DIR__, "../contracts/20261223120000_paystack_renewal_winners.sql")),
      "SELECT 1"
    )

    # Either verification can commit first. Derive the review queue from durable
    # evidence so there is no second write or post-commit dispatch to lose.
    execute(
      """
      CREATE OR REPLACE VIEW paystack_renewal_excesses AS
      SELECT DISTINCT ON (winner.renewal_attempt_id, extra.provider_transaction_id)
             winner.renewal_attempt_id,
             applied.id AS payment_application_id,
             paid.provider_transaction_id AS applied_transaction_id,
             candidate.id AS collection_attempt_id,
             extra.payment_intent_id,
             extra.id AS payment_attempt_id,
             extra.provider_transaction_id,
             extra.provider_reference,
             extra.amount_minor,
             extra.currency,
             extra.observed_at
      FROM renewal_collection_attempts winner
      JOIN renewal_attempts renewal ON renewal.id = winner.renewal_attempt_id
      JOIN payment_applications applied ON applied.order_id = renewal.order_id
        AND applied.payment_intent_id = winner.payment_intent_id
        AND applied.application_key = 'paid_apply:order:' || renewal.order_id::text
      JOIN payment_outcome_certifications cert ON cert.payment_intent_id = winner.payment_intent_id
        AND cert.payment_attempt_id = applied.renewal_payment_attempt_id
        AND cert.financial_outcome = 'verified_success'
      JOIN payment_attempts paid ON paid.id = cert.payment_attempt_id
        AND paid.payment_intent_id = applied.payment_intent_id
      JOIN renewal_collection_attempts candidate ON candidate.renewal_attempt_id = renewal.id
        AND candidate.dispatch_state = 'may_have_been_reached'
      JOIN payment_intents intent ON intent.id = candidate.payment_intent_id
        AND intent.order_id = renewal.order_id AND intent.provider = 'paystack'
        AND intent.provider_request_reference = 'renewal-' || replace(candidate.id::text, '-', '')
      JOIN payment_attempts extra ON extra.payment_intent_id = intent.id
        AND extra.provider_reference = intent.provider_request_reference
        AND extra.provider_reference_kind = 'transaction_reference'
        AND extra.amount_minor = intent.amount_received_minor AND extra.currency = intent.currency
      WHERE winner.dispatch_state = 'may_have_been_reached'
        AND paid.provider = 'paystack' AND paid.provider_environment = 'test'
        AND paid.provider_transaction_id ~ '^[1-9][0-9]*$'
        AND extra.provider = 'paystack' AND extra.provider_environment = 'test'
        AND extra.observation_source = 'verification' AND extra.outcome = 'authoritative_success'
        AND extra.raw_provider_status = 'success' AND extra.currency = 'ZAR' AND extra.amount_minor > 0
        AND extra.provider_transaction_id ~ '^[1-9][0-9]*$'
        AND extra.provider_transaction_id <> paid.provider_transaction_id
      ORDER BY winner.renewal_attempt_id, extra.provider_transaction_id, extra.id
      """,
      "DROP VIEW paystack_renewal_excesses"
    )
  end
end
