defmodule Store.Payments.Inputs.LateSubscriptionConsentInput do
  @moduledoc "Staff-confirmed terms for one original subscription line and exact late payment binding."

  defstruct [
    :request_id,
    :user_id,
    :binding_id,
    :order_line_item_id,
    :plan_revision_id,
    :supersedes_id,
    :unit_amount_minor,
    :quantity,
    :currency,
    :interval_unit,
    :interval_count,
    :billing_timezone,
    :starts_at,
    :customer_confirmed?,
    :availability_confirmed?,
    :recurring_confirmed?,
    :start_confirmed?
  ]

  @type t :: %__MODULE__{
          request_id: Ecto.UUID.t(),
          user_id: Ecto.UUID.t(),
          binding_id: Ecto.UUID.t(),
          order_line_item_id: Ecto.UUID.t(),
          plan_revision_id: Ecto.UUID.t(),
          supersedes_id: Ecto.UUID.t() | nil,
          unit_amount_minor: non_neg_integer(),
          quantity: pos_integer(),
          currency: String.t(),
          interval_unit: :day | :month | :year,
          interval_count: pos_integer(),
          billing_timezone: String.t(),
          starts_at: DateTime.t(),
          customer_confirmed?: boolean(),
          availability_confirmed?: boolean(),
          recurring_confirmed?: boolean(),
          start_confirmed?: boolean()
        }

  def valid?(
        %__MODULE__{
          customer_confirmed?: true,
          availability_confirmed?: true,
          recurring_confirmed?: true,
          start_confirmed?: true,
          starts_at: %DateTime{time_zone: "Etc/UTC", utc_offset: 0, std_offset: 0},
          currency: "ZAR",
          interval_unit: unit
        } = input
      )
      when unit in [:day, :month, :year] do
    ids = [
      input.request_id,
      input.user_id,
      input.binding_id,
      input.order_line_item_id,
      input.plan_revision_id
    ]

    Enum.all?(ids, &valid_id?/1) and
      (is_nil(input.supersedes_id) or valid_id?(input.supersedes_id)) and
      is_integer(input.unit_amount_minor) and is_integer(input.quantity) and
      is_integer(input.interval_count) and
      is_binary(input.billing_timezone)
  end

  def valid?(_), do: false
  defp valid_id?(id), do: is_binary(id) and match?({:ok, ^id}, Ecto.UUID.cast(id))
end
