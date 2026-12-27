defmodule Store.Orders.MembershipAcceptanceManifest do
  @moduledoc """
  Read-only projection of the offer revisions needed by one Order.

  A future writer must set its transaction-local budgets before deriving this
  projection, invoke the lock helper once, and recheck it in the same restricted
  transaction before writing. This module acquires no locks and proves neither
  acceptance nor replay. Offer fingerprints are distinct from target fingerprints.
  """

  require Ash.Query
  alias Store.Orders.{Order, OrderLineComponentAllocationSet, OrderLineItem}
  alias Store.Pricing.MembershipOfferRevision
  alias Store.Repo

  defmodule Proposal do
    @moduledoc "An occurrence and its accepted Pricing identity."
    @enforce_keys [:order_id, :occurrence_key, :offer_revision_id, :offer_fingerprint]
    defstruct @enforce_keys
  end

  @enforce_keys [
    :order_id,
    :proposals,
    :persisted_bindings,
    :persisted_evidence,
    :bindings,
    :revision_ids
  ]
  defstruct @enforce_keys

  @doc "Derive a complete projection within the caller's transaction."
  def derive(order_id, proposals) do
    with true <- Repo.in_transaction?() and uuid_v7?(order_id) and is_list(proposals),
         {:ok, proposal_bindings} <- proposal_bindings(proposals, order_id),
         {:ok, %Order{} = order} <-
           Ash.get(Order, order_id,
             domain: Store.Orders,
             authorize?: false
           ),
         true <-
           is_binary(order.currency_code) and Regex.match?(~r/\A[A-Z]{3}\z/, order.currency_code),
         {:ok, lines} <- read_lines(order_id),
         {:ok, headers} <- read_headers(order_id),
         {:ok, persisted} <- persisted_bindings(lines, headers, order.currency_code),
         {:ok, bindings} <- merge_bindings(persisted, proposal_bindings),
         true <- map_size(bindings) > 0,
         revision_ids <-
           bindings |> Map.values() |> Enum.uniq() |> Enum.sort_by(&Ecto.UUID.dump!/1),
         {:ok, revisions} <- read_revisions(revision_ids),
         true <- valid_revisions?(revisions, revision_ids, order.currency_code, proposals) do
      {:ok,
       %__MODULE__{
         order_id: order_id,
         proposals: proposals,
         persisted_bindings: persisted,
         persisted_evidence: persisted_evidence(lines, headers),
         bindings: bindings,
         revision_ids: revision_ids
       }}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_membership_acceptance_manifest}
    end
  end

  @doc "Re-derive with the original proposals and reject any changed persisted bindings."
  def recheck(%__MODULE__{} = initial) do
    # Compare the stored evidence too. A newly persisted proposal can leave
    # both the merged bindings and the revision list unchanged.
    case derive(initial.order_id, initial.proposals) do
      {:ok, ^initial} -> :ok
      {:ok, _changed} -> {:error, :stale_membership_acceptance_manifest}
      {:error, _} = error -> error
    end
  end

  defp read_lines(order_id) do
    OrderLineItem
    |> Ash.Query.select([
      :id,
      :membership_occurrence_key_snapshot,
      :membership_offer_revision_id_snapshot,
      :currency,
      :quantity
    ])
    |> Ash.Query.filter(order_id == ^order_id and not is_nil(membership_occurrence_key_snapshot))
    |> Ash.read(domain: Store.Orders, authorize?: false)
  end

  defp read_headers(order_id) do
    OrderLineComponentAllocationSet
    |> Ash.Query.select([:id, :occurrence_key, :offer_revision_id, :currency, :accepted_at])
    |> Ash.Query.filter(order_id == ^order_id)
    |> Ash.read(domain: Store.Orders, authorize?: false)
  end

  defp read_revisions(ids) do
    MembershipOfferRevision
    |> Ash.Query.filter(id in ^ids)
    |> Ash.read(domain: Store.Pricing, authorize?: false)
  end

  defp proposal_bindings(proposals, order_id) do
    Enum.reduce_while(proposals, {:ok, %{}}, fn
      %Proposal{
        order_id: ^order_id,
        occurrence_key: occurrence,
        offer_revision_id: revision,
        offer_fingerprint: fingerprint
      },
      {:ok, acc} ->
        if uuid_v7?(occurrence) and
             uuid_v7?(revision) and fingerprint?(fingerprint) and
             not Map.has_key?(acc, occurrence) do
          {:cont, {:ok, Map.put(acc, occurrence, revision)}}
        else
          {:halt, {:error, :invalid_membership_acceptance_manifest}}
        end

      _, _ ->
        {:halt, {:error, :invalid_membership_acceptance_manifest}}
    end)
  end

  defp persisted_evidence(lines, headers) do
    %{
      lines:
        Map.new(
          lines,
          &{&1.id,
           {&1.membership_occurrence_key_snapshot, &1.membership_offer_revision_id_snapshot}}
        ),
      headers:
        Map.new(headers, &{&1.id, {&1.occurrence_key, &1.offer_revision_id, &1.accepted_at}})
    }
  end

  defp persisted_bindings(lines, headers, currency) do
    groups = Enum.group_by(lines, & &1.membership_occurrence_key_snapshot)

    with true <-
           Enum.all?(groups, fn {occurrence, group} ->
             uuid_v7?(occurrence) and length(group) in 1..16 and
               Enum.all?(
                 group,
                 &(uuid_v7?(&1.membership_offer_revision_id_snapshot) and &1.currency == currency and
                     &1.quantity == 1)
               ) and
               length(Enum.uniq_by(group, & &1.membership_offer_revision_id_snapshot)) == 1
           end),
         line_bindings <-
           Map.new(groups, fn {key, [line | _]} ->
             {key, line.membership_offer_revision_id_snapshot}
           end),
         true <-
           Enum.all?(
             headers,
             &(uuid_v7?(&1.occurrence_key) and uuid_v7?(&1.offer_revision_id) and
                 &1.currency == currency)
           ),
         header_bindings <- Map.new(headers, &{&1.occurrence_key, &1.offer_revision_id}),
         true <- map_size(header_bindings) == length(headers),
         {:ok, bindings} <- merge_bindings(line_bindings, header_bindings) do
      {:ok, bindings}
    else
      _ -> {:error, :invalid_membership_acceptance_manifest}
    end
  end

  defp merge_bindings(left, right) do
    if Enum.all?(right, fn {key, revision} ->
         not Map.has_key?(left, key) or left[key] == revision
       end) do
      {:ok, Map.merge(left, right)}
    else
      {:error, :invalid_membership_acceptance_manifest}
    end
  end

  defp valid_revisions?(revisions, ids, currency, proposals) do
    by_id = Map.new(revisions, &{&1.id, &1})

    length(revisions) == length(ids) and
      Enum.all?(
        revisions,
        &(&1.status == "accepted" and not is_nil(&1.accepted_at) and &1.currency == currency and
            fingerprint?(&1.fingerprint))
      ) and
      Enum.all?(
        proposals,
        &(Map.fetch!(by_id, &1.offer_revision_id).fingerprint == &1.offer_fingerprint)
      )
  end

  defp fingerprint?(value), do: is_binary(value) and Regex.match?(~r/\A[0-9a-f]{64}\z/, value)

  defp uuid_v7?(value) when is_binary(value) do
    case Ecto.UUID.dump(value) do
      {:ok, <<_::48, 7::4, _::12, 2::2, _::62>> = raw} -> Ecto.UUID.load!(raw) == value
      _ -> false
    end
  end

  defp uuid_v7?(_), do: false
end
