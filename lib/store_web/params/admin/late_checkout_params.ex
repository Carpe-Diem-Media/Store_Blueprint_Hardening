defmodule StoreWeb.Params.Admin.LateCheckoutParams do
  @moduledoc false
  alias Store.Payments.Queries.LateCheckoutQuery

  def query(params) when is_map(params) do
    with {:ok, ref} <- order_ref(Map.get(params, "order_ref")),
         {:ok, cursor} <- cursor(Map.get(params, "before_id")) do
      {:ok, %LateCheckoutQuery{order_ref: ref, before_id: cursor, limit: 26}}
    end
  end

  defp order_ref(nil), do: {:ok, nil}

  defp order_ref(ref) when is_binary(ref) and byte_size(ref) <= 255 do
    case String.trim(ref) do
      "" -> {:ok, nil}
      value -> {:ok, value}
    end
  end

  defp order_ref(_), do: :error

  defp cursor(nil), do: {:ok, nil}

  defp cursor(value) when is_binary(value) do
    case Ecto.UUID.cast(value) do
      {:ok, ^value} -> {:ok, value}
      _ -> :error
    end
  end

  defp cursor(_), do: :error
end
