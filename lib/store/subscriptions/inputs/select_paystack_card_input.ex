defmodule Store.Subscriptions.Inputs.SelectPaystackCardInput do
  @moduledoc "An explicit purchase selection against the binding generation shown to the owner."
  alias Store.Support.Errors.Error

  @enforce_keys [:purchase_intent_id, :expected_generation]
  defstruct @enforce_keys

  def new(%{"purchase_intent_id" => id, "expected_generation" => version})
      when is_binary(version) and byte_size(version) <= 19 do
    case Integer.parse(version) do
      {generation, ""} -> new(%{purchase_intent_id: id, expected_generation: generation})
      _ -> invalid()
    end
  end

  def new(%{purchase_intent_id: id, expected_generation: generation})
      when is_binary(id) and is_integer(generation) and generation >= 0 do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} -> {:ok, %__MODULE__{purchase_intent_id: uuid, expected_generation: generation}}
      :error -> invalid()
    end
  end

  def new(_), do: invalid()
  defp invalid, do: {:error, Error.new("VALIDATION_ERROR", "Invalid card selection")}
end
