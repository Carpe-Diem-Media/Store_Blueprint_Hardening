defmodule Store.Repo.Migrations.ProviderSetupExpiries do
  use Ecto.Migration

  def change do
    create table(:provider_setup_expiries, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :order_id, references(:orders, type: :uuid, on_delete: :restrict), null: false
      add :setup_started_at, :utc_datetime_usec, null: false
      add :expired_at, :utc_datetime_usec, null: false
      add :released_count, :integer, null: false
    end

    create unique_index(:provider_setup_expiries, [:order_id])
  end
end
