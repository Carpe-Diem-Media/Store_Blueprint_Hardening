defmodule Store.Repo.Migrations.LateSubscriptionConsents do
  use Ecto.Migration

  def change do
    create table(:late_subscription_consents, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :request_id, :uuid, null: false
      add :actor_id, references(:users, type: :uuid), null: false
      add :user_id, references(:users, type: :uuid), null: false
      add :binding_id, references(:late_subscription_bindings, type: :uuid), null: false
      add :order_line_item_id, references(:order_line_items, type: :uuid), null: false
      add :plan_revision_id, references(:plan_revisions, type: :uuid), null: false
      add :supersedes_id, references(:late_subscription_consents, type: :uuid)
      add :unit_amount_minor, :bigint, null: false
      add :quantity, :bigint, null: false
      add :currency, :text, null: false
      add :interval_unit, :text, null: false
      add :interval_count, :bigint, null: false
      add :billing_timezone, :text, null: false
      add :starts_at, :utc_datetime_usec, null: false
      add :confirmed_at, :utc_datetime_usec, null: false
      add :customer_confirmed, :boolean, null: false
      add :availability_confirmed, :boolean, null: false
      add :recurring_confirmed, :boolean, null: false
      add :start_confirmed, :boolean, null: false
    end

    create unique_index(:late_subscription_consents, [:request_id])

    create unique_index(:late_subscription_consents, [:order_line_item_id],
             where: "supersedes_id IS NULL",
             name: :late_subscription_consent_root
           )

    create unique_index(:late_subscription_consents, [:supersedes_id])
    create index(:late_subscription_consents, [:order_line_item_id])

    create constraint(:late_subscription_consents, :late_subscription_consent_valid,
             check: """
             customer_confirmed AND availability_confirmed AND recurring_confirmed AND start_confirmed
             AND starts_at >= confirmed_at AND currency='ZAR' AND quantity > 0
             AND unit_amount_minor >= 0 AND interval_count > 0 AND interval_unit IN ('day','month','year')
             """
           )
  end
end
