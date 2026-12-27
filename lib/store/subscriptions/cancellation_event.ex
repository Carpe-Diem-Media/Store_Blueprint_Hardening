defmodule Store.Subscriptions.CancellationEvent do
  @moduledoc "Append-only evidence of cancellation instructions and their outcomes."
  use Ash.Resource,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    domain: Store.Subscriptions

  attributes do
    uuid_v7_primary_key(:id)
    attribute(:aggregate_version, :integer, allow_nil?: false, public?: true)
    attribute(:event, :string, allow_nil?: false, public?: true)
    attribute(:boundary_at, :utc_datetime_usec, public?: true)
    # Preserve the original attempt identity independently of its retention.
    attribute(:renewal_attempt_id, :uuid, public?: true)
    create_timestamp(:inserted_at)
  end

  relationships do
    belongs_to :subscription, Store.Subscriptions.Subscription do
      allow_nil?(false)
      attribute_writable?(true)
      public?(true)
    end
  end

  actions do
    defaults([:read])

    create :record do
      public?(false)
      accept([:subscription_id, :renewal_attempt_id, :aggregate_version, :event, :boundary_at])
    end
  end

  postgres do
    table("subscription_cancellation_events")
    repo(Store.Repo)

    references do
      reference(:subscription, on_delete: :delete)
    end

    check_constraints do
      check_constraint(:event, "subscription_cancellation_events_kind_check",
        check: "event IN ('scheduled', 'rescinded', 'terminated')"
      )
    end

    custom_indexes do
      index([:subscription_id, :aggregate_version],
        unique: true,
        name: "subscription_cancellation_events_version_index"
      )
    end
  end

  policies do
    policy action_type([:read, :create]) do
      authorize_if(context_equals(:system?, true))
    end
  end
end
