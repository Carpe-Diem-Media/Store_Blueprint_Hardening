defmodule Store.Orders.MembershipAllocationFingerprint do
  @moduledoc false

  alias Store.Subscriptions.CompositionSnapshot

  @doc false
  def target(subscription_id, %DateTime{} = effective_at, components) do
    with {:ok, subscription} <- uuid_v7(subscription_id),
         {:ok, descriptors} <- CompositionSnapshot.validated_v2_component_descriptor(components) do
      {:ok,
       digest(
         {:membership_allocation_target, 1, subscription,
          DateTime.to_unix(effective_at, :microsecond), descriptors}
       )}
    else
      _ -> {:error, :invalid_target}
    end
  end

  def target(_, _, _), do: {:error, :invalid_target}

  @doc false
  def allocation(header, rows) when is_map(header) and is_list(rows) do
    with {:ok, order} <- uuid_v7(header[:order_id]),
         {:ok, occurrence} <- uuid_v7(header[:occurrence_key]),
         {:ok, offer} <- uuid_v7(header[:offer_revision_id]),
         true <- fingerprint?(header[:offer_fingerprint]),
         true <- fingerprint?(header[:target_fingerprint]),
         "v1" <- header[:allocation_rule_version],
         currency when is_binary(currency) <- header[:currency],
         true <- Regex.match?(~r/\A[A-Z]{3}\z/, currency),
         {:ok, descriptors} <- row_descriptors(rows) do
      {:ok,
       digest(
         {:membership_allocation, 1, order, occurrence, offer, header[:offer_fingerprint],
          header[:target_fingerprint], "v1", currency, descriptors}
       )}
    else
      _ -> {:error, :invalid_allocation}
    end
  end

  def allocation(_, _), do: {:error, :invalid_allocation}

  defp row_descriptors(rows) do
    Enum.reduce_while(rows, {:ok, []}, fn row, {:ok, descriptors} ->
      case row_descriptor(row) do
        {:ok, descriptor} -> {:cont, {:ok, [descriptor | descriptors]}}
        :error -> {:halt, :error}
      end
    end)
    |> case do
      {:ok, descriptors} -> {:ok, Enum.sort(descriptors)}
      :error -> :error
    end
  end

  defp row_descriptor(row) when is_map(row) do
    with {:ok, instance} <- uuid_v7(row[:component_instance_id]),
         {:ok, component} <- uuid_v7(row[:offer_component_id]),
         {:ok, evaluation} <- uuid_v7(row[:evaluation_line_id]),
         {:ok, line} <- uuid_v7(row[:order_line_item_id]),
         gross when is_integer(gross) and gross >= 0 <- row[:gross_minor],
         discount when is_integer(discount) and discount >= 0 <- row[:discount_minor],
         net when is_integer(net) and net >= 0 <- row[:net_minor],
         tax when is_integer(tax) and tax >= 0 <- row[:tax_minor] do
      {:ok, {instance, component, evaluation, line, gross, discount, net, tax}}
    else
      _ -> :error
    end
  end

  defp row_descriptor(_), do: :error

  defp uuid_v7(value) do
    with {:ok, binary} <- Ecto.UUID.dump(value),
         <<_::48, 7::4, _::12, 2::2, _::62>> <- binary do
      {:ok, binary}
    else
      _ -> :error
    end
  end

  defp fingerprint?(value) when is_binary(value),
    do: Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp fingerprint?(_), do: false

  defp digest(tuple) do
    :crypto.hash(:sha256, :erlang.term_to_binary(tuple, [:deterministic]))
    |> Base.encode16(case: :lower)
  end
end
