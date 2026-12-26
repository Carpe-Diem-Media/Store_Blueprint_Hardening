defmodule Store.Repo.Migrations.LateSubscriptionBindings do
  use Ecto.Migration

  def change do
    create table(:late_subscription_bindings, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")

      add :payment_intent_id,
          references(:paystack_purchase_bindings, column: :payment_intent_id, type: :uuid),
          null: false

      add :payment_attempt_id,
          references(:payment_outcome_certifications, column: :payment_attempt_id, type: :uuid),
          null: false

      add :user_id, references(:users, type: :uuid), null: false
      add :transaction_id, :text, null: false
      add :encrypted_authorization, :binary, null: false

      add :verified_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', clock_timestamp())")
    end

    create unique_index(:late_subscription_bindings, [:transaction_id])
    create unique_index(:late_subscription_bindings, [:payment_attempt_id])
  end
end
