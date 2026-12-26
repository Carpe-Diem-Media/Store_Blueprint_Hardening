defmodule Store.Repo.Migrations.LateRefundReservations do
  use Ecto.Migration

  def change do
    create table(:late_refund_reservations, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :request_id, :uuid, null: false
      add :actor_id, references(:users, type: :uuid, on_delete: :restrict), null: false

      add :order_id,
          references(:provider_setup_expiries,
            column: :order_id,
            type: :uuid,
            on_delete: :restrict
          ),
          null: false

      add :payment_intent_id, references(:payment_intents, type: :uuid, on_delete: :restrict),
        null: false

      add :payment_attempt_id,
          references(:payment_outcome_certifications,
            column: :payment_attempt_id,
            type: :uuid,
            on_delete: :restrict
          ),
          null: false

      add :provider_transaction_id, :text, null: false
      add :currency, :text, null: false
      add :gross_minor, :bigint, null: false
      add :available_before_minor, :bigint, null: false
      add :amount_minor, :bigint, null: false
      add :reason, :text, null: false
      add :customer_confirmed, :boolean, null: false

      add :approved_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', clock_timestamp())")
    end

    create unique_index(:late_refund_reservations, [:request_id])

    create index(:late_refund_reservations, [:payment_intent_id, :provider_transaction_id],
             name: :late_refund_reservations_payment_intent_id_provider_transaction
           )

    create constraint(:late_refund_reservations, :late_refund_approval_valid,
             check: """
             customer_confirmed AND currency = 'ZAR' AND amount_minor > 0
             AND amount_minor <= available_before_minor AND available_before_minor <= gross_minor
             AND length(btrim(reason)) BETWEEN 1 AND 500 AND provider_transaction_id ~ '^[1-9][0-9]*$'
             """
           )
  end
end
