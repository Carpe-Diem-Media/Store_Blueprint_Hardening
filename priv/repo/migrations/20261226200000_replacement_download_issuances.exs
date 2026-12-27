defmodule Store.Repo.Migrations.ReplacementDownloadIssuances do
  use Ecto.Migration

  def change do
    create table(:replacement_download_issuances, primary_key: false) do
      add :id, :uuid, primary_key: true, default: fragment("uuid_generate_v7()")
      add :grant_id, references(:download_grants, type: :uuid), null: false
      add :slot, :bigint, null: false

      add :issued_at, :utc_datetime_usec,
        null: false,
        default: fragment("timezone('utc', clock_timestamp())")
    end

    create unique_index(:replacement_download_issuances, [:grant_id, :slot])
  end
end
