defmodule Store.Orders.MembershipLinePresentation do
  @moduledoc """
  Non-financial snapshots for a new marked Order line. The protected source
  supplies the line identity, position and labels. This shape does not grant
  authority to create a line or choose a price, currency or tax rate.
  """

  @enforce_keys [:order_line_item_id, :line_no, :sku_snapshot, :product_title_snapshot]
  defstruct @enforce_keys
  @keys Enum.sort([:__struct__ | @enforce_keys])

  @type t :: %__MODULE__{
          order_line_item_id: String.t(),
          line_no: pos_integer(),
          sku_snapshot: String.t(),
          product_title_snapshot: String.t()
        }

  @doc false
  def valid?(%__MODULE__{} = line) do
    Enum.sort(Map.keys(line)) == @keys and
      is_integer(line.line_no) and line.line_no > 0 and
      label?(line.sku_snapshot) and label?(line.product_title_snapshot)
  end

  def valid?(_), do: false

  defp label?(value), do: is_binary(value) and String.valid?(value) and String.trim(value) != ""
end
