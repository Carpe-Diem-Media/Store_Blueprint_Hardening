Code.require_file("membership_line_source.exs", __DIR__)

defmodule Store.Orders.MembershipAllocationWriter do
  @moduledoc """
  Private writer release only. The caller owns fixed admission and the
  authenticated, budgeted outer transaction. Only a fresh classification
  may stage lines. A staged result remains provisional until COMMIT.
  Storage identities are internal and never participate in retry equality.
  """

  alias Store.Orders.{
    MembershipAcceptanceLock,
    MembershipAllocationPreparation,
    MembershipLineSource,
    MembershipOccurrence
  }

  alias Store.Repo

  @type entry :: {MembershipOccurrence.t(), String.t(), %{String.t() => String.t()}}

  @doc "The read-only route never locks or stages, even on a miss."
  def lookup!(occurrences) do
    case MembershipOccurrence.resolve_batch_for_system(occurrences) do
      {:replay, _} = replay -> replay
      :conflict -> :conflict
      :new -> :new
      _ -> Repo.rollback(:replay_failed)
    end
  end

  @spec accept!(integer(), [entry()], MembershipLineSource.t()) ::
          {:staged, list()} | {:replay, list()} | no_return()
  def accept!(backend, entries, source) do
    occurrences = Enum.map(entries, &elem(&1, 0))

    case prepare_batch!(backend, occurrences, source) do
      {:replay, _} = replay -> replay
      {:prepared, prepared} -> persist_prepared!(backend, entries, prepared)
    end
  end

  # The separate deferred control and TEST binding checks use the two
  # phases directly. The normal command has no prepared-result argument.
  @doc false
  def prepare_batch!(backend, occurrences, source) do
    true = Repo.in_transaction?()

    case MembershipAcceptanceLock.classify_for_system(occurrences, backend) do
      :fresh ->
        :ok = MembershipLineSource.stage!(backend, occurrences, source)
        {:prepared, Enum.map(occurrences, &prepare!/1)}

      {:replay, _} = replay ->
        replay

      :conflict ->
        Repo.rollback(:conflict)

      {:error, reason} ->
        Repo.rollback(reason)

      _ ->
        Repo.rollback(:unexpected_membership_evidence)
    end
  end

  defp prepare!(occurrence) do
    case MembershipAllocationPreparation.prepare_for_system(occurrence) do
      {:prepared, header, [_ | _] = rows} -> {header, rows}
      {:error, reason} -> Repo.rollback(reason)
      _ -> Repo.rollback(:unexpected_membership_evidence)
    end
  end

  @doc false
  def persist_prepared!(backend, entries, prepared) do
    true = Repo.in_transaction?()
    bound = bind!(entries, prepared)

    sets =
      Enum.map(bound, fn {set, children, header, rows} ->
        persist!(backend, set, children, header, rows)
        dump(set)
      end)

    # The immediate AFTER UPDATE trigger validates the whole Order.
    # All transitions must be visible together at statement end.
    count = length(sets)

    %{connection_id: ^backend, num_rows: ^count} =
      Repo.query!(
        """
        UPDATE public.order_line_component_allocation_sets SET accepted_at=now()
        WHERE id=ANY($1::uuid[]) AND accepted_at IS NULL
        """,
        [sets]
      )

    {:staged, prepared}
  end

  # Check the whole batch before inserting even the first header. Never
  # pair a proposal with preparation by position or truncate a longer side.
  defp bind!([{first, _, _} | _] = entries, prepared) do
    index = Map.new(prepared, fn {header, _} = evidence -> {header.occurrence_key, evidence} end)

    unless map_size(index) == length(prepared) and length(entries) == length(prepared) and
             length(Enum.uniq_by(entries, fn {p, _, _} -> p.occurrence_key end)) ==
               length(entries) do
      Repo.rollback(:invalid_membership_storage)
    end

    Enum.map(entries, fn {p, set, children} ->
      with true <- p.order_id == first.order_id,
           {:ok, {header, rows}} <- Map.fetch(index, p.occurrence_key),
           true <- MembershipOccurrence.matches_allocation?(p, header, rows),
           true <- MapSet.new(Map.keys(children)) == MapSet.new(rows, & &1.component_instance_id) do
        {set, children, header, rows}
      else
        _ -> Repo.rollback(:invalid_membership_storage)
      end
    end)
  end

  defp persist!(backend, set, children, h, rows) do
    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_component_allocation_sets
          (id,order_id,offer_revision_id,occurrence_key,target_fingerprint,allocation_fingerprint,
           pricing_fingerprint,allocation_rule_version,currency,tax_context)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
        """,
        [
          dump(set),
          dump(h.order_id),
          dump(h.offer_revision_id),
          dump(h.occurrence_key),
          h.target_fingerprint,
          h.allocation_fingerprint,
          h.pricing_fingerprint,
          h.allocation_rule_version,
          h.currency,
          h.tax_context
        ]
      )

    Enum.each(rows, fn row ->
      insert_child!(backend, set, Map.fetch!(children, row.component_instance_id), row)
    end)
  end

  defp insert_child!(backend, set, child, row) do
    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_component_allocations
          (id,allocation_set_id,order_line_item_id,offer_component_id,component_instance_id,evaluation_line_id,
           gross_minor,discount_minor,net_minor,tax_minor)
        VALUES ($1,$2,$3,$4,$5,$6,$7,$8,$9,$10)
        """,
        Enum.map(
          [
            child,
            set,
            row.order_line_item_id,
            row.offer_component_id,
            row.component_instance_id,
            row.evaluation_line_id
          ],
          &dump/1
        ) ++ [row.gross_minor, row.discount_minor, row.net_minor, row.tax_minor],
        telemetry_options: [operation: :insert_membership_child]
      )
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
end
