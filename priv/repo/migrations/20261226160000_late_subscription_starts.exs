defmodule Store.Repo.Migrations.LateSubscriptionStarts do
  use Ecto.Migration

  def change do
    create table(:late_subscription_starts, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :allocation_id, references(:late_checkout_allocations, type: :uuid), null: false
      add :consent_id, references(:late_subscription_consents, type: :uuid), null: false
      add :original_line_id, references(:order_line_items, type: :uuid), null: false
      add :replacement_line_id, references(:order_line_items, type: :uuid), null: false
      add :starts_at, :utc_datetime_usec, null: false
    end

    for key <- [:consent_id, :original_line_id, :replacement_line_id] do
      create unique_index(:late_subscription_starts, [key])
    end

    create index(:late_subscription_starts, [:allocation_id])
    create index(:late_subscription_starts, [:starts_at, :id])
  end
end
