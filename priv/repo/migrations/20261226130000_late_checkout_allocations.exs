defmodule Store.Repo.Migrations.LateCheckoutAllocations do
  use Ecto.Migration

  def change do
    create table(:late_checkout_allocations, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :request_id, :uuid, null: false
      add :actor_id, references(:users, type: :uuid), null: false

      add :order_id, references(:provider_setup_expiries, column: :order_id, type: :uuid),
        null: false

      add :replacement_order_id, references(:orders, type: :uuid), null: false
      add :payment_application_id, references(:payment_applications, type: :uuid), null: false
      add :payment_intent_id, references(:payment_intents, type: :uuid), null: false

      add :payment_attempt_id,
          references(:payment_outcome_certifications, column: :payment_attempt_id, type: :uuid),
          null: false

      add :provider_transaction_id, :text, null: false
      add :amount_minor, :bigint, null: false
      add :currency, :text, null: false
      add :customer_confirmed, :boolean, null: false
      add :availability_confirmed, :boolean, null: false

      add :approved_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', clock_timestamp())")
    end

    for key <- [:request_id, :order_id, :replacement_order_id, :payment_application_id] do
      create unique_index(:late_checkout_allocations, [key])
    end

    create unique_index(
             :late_checkout_allocations,
             [:payment_intent_id, :provider_transaction_id],
             name: :late_checkout_allocations_charge
           )

    create constraint(:late_checkout_allocations, :late_checkout_allocation_valid,
             check: """
             order_id <> replacement_order_id AND customer_confirmed AND availability_confirmed
             AND amount_minor > 0 AND currency = 'ZAR' AND provider_transaction_id ~ '^[1-9][0-9]*$'
             """
           )
  end
end
