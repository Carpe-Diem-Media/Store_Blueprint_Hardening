defmodule Store.Repo.Migrations.PaystackLateCheckouts do
  use Ecto.Migration

  def change do
    # A verification can outlast setup before the cancellation sweep takes the lock.
    create table(:paystack_checkout_review_holds, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :order_id, references(:orders, type: :uuid, on_delete: :restrict), null: false

      add :payment_attempt_id,
          references(:payment_outcome_certifications,
            column: :payment_attempt_id,
            type: :uuid,
            on_delete: :restrict
          ),
          null: false

      add :deadline_at, :utc_datetime_usec, null: false
    end

    create unique_index(:paystack_checkout_review_holds, [:order_id])

    # The certification outlives the application transaction. This also surfaces
    # historical cancelled orders without fabricating an expiry reason for them.
    execute(
      """
      CREATE VIEW paystack_late_checkouts AS
      SELECT DISTINCT ON (i.id, a.provider_transaction_id)
        o.id AS order_id, o.order_ref, i.id AS payment_intent_id,
        a.id AS payment_attempt_id, a.provider_reference, a.provider_transaction_id,
        a.amount_minor, a.currency, a.observed_at, x.setup_started_at, x.expired_at,
        x.released_count, h.deadline_at,
        CASE WHEN x.id IS NOT NULL THEN 'setup_expired'
             WHEN o.state = 'cancelled' THEN 'cancellation_unconfirmed'
             ELSE 'deadline_reached' END AS provenance
      FROM payment_outcome_certifications c
      JOIN payment_attempts a ON a.id = c.payment_attempt_id AND a.payment_intent_id = c.payment_intent_id
      JOIN payment_intents i ON i.id = c.payment_intent_id
      JOIN orders o ON o.id = i.order_id
      LEFT JOIN provider_setup_expiries x ON x.order_id = o.id
      LEFT JOIN paystack_checkout_review_holds h ON h.order_id = o.id
      WHERE (o.state = 'cancelled' OR h.id IS NOT NULL)
        AND c.financial_outcome = 'verified_success'
        AND i.provider = 'paystack' AND i.purpose = 'order_checkout'
        AND i.provider_request_reference = 'checkout-' || replace(o.id::text, '-', '')
        AND a.provider = 'paystack' AND a.provider_environment = 'test'
        AND a.observation_source = 'verification' AND a.outcome = 'authoritative_success'
        AND a.raw_provider_status = 'success' AND a.provider_reference_kind = 'transaction_reference'
        AND a.provider_reference = i.provider_request_reference
        AND a.provider_transaction_id ~ '^[1-9][0-9]*$'
        AND (i.provider_payment_id IS NULL OR a.provider_transaction_id = i.provider_payment_id)
        AND a.amount_minor = i.amount_received_minor AND a.amount_minor = o.grand_total_minor
        AND a.amount_minor > 0 AND a.currency = 'ZAR' AND i.currency = 'ZAR' AND o.currency_code = 'ZAR'
        AND NOT EXISTS (SELECT 1 FROM payment_applications p WHERE p.order_id = o.id)
      ORDER BY i.id, a.provider_transaction_id, a.id
      """,
      "DROP VIEW paystack_late_checkouts"
    )
  end
end
