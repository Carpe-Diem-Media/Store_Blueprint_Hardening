defmodule Store.Repo.Migrations.PaystackPurchaseBindings do
  use Ecto.Migration

  def change do
    create table(:paystack_purchase_bindings, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")

      add :payment_intent_id, references(:payment_intents, type: :uuid, on_delete: :delete_all),
        null: false

      add :user_id, references(:users, type: :uuid), null: false
      add :encrypted_email, :binary
      add :encrypted_authorization, :binary
      add :transaction_id, :text
    end

    create unique_index(:paystack_purchase_bindings, [:payment_intent_id])
    create unique_index(:paystack_purchase_bindings, [:transaction_id])

    create constraint(:paystack_purchase_bindings, :paystack_purchase_binding_state,
             check: """
             (encrypted_email IS NOT NULL AND encrypted_authorization IS NULL AND transaction_id IS NULL)
             OR (encrypted_email IS NULL AND encrypted_authorization IS NOT NULL AND transaction_id IS NOT NULL)
             """
           )
  end
end
