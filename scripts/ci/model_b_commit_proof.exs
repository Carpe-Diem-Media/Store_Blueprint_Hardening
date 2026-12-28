# Fixed DEV/TEST occurrence only. No application entrypoint or external proposal.
defmodule CommitProof do
  alias Ash.Error.Forbidden
  alias Store.MembershipTransactionProof
  alias Store.Orders.{Facade, MembershipAllocationFingerprint, MembershipOccurrence}
  alias Store.Pricing.MembershipOfferRevision
  alias Store.Repo

  @order "01940000-0000-7000-8000-000000000001"
  @revision "01940000-0000-7000-8000-000000000002"
  @occurrence "01940000-0000-7000-8000-000000000003"
  @rate "01940000-0000-7000-8000-000000000004"
  # Deliberately reverse the instance order. Only the instance binds a child ID.
  @prefix "01940000-0000-7000-8000-0000000000"
  @components [
    %{
      offer: @prefix <> "25",
      definition: @prefix <> "26",
      instance: @prefix <> "27",
      child: @prefix <> "32",
      gross: 15,
      scope: "extra.two"
    },
    %{
      offer: @prefix <> "15",
      definition: @prefix <> "16",
      instance: @prefix <> "17",
      child: @prefix <> "22",
      gross: 25,
      scope: "extra.one"
    },
    %{
      offer: @prefix <> "05",
      definition: @prefix <> "06",
      instance: @prefix <> "07",
      child: @prefix <> "12",
      gross: 60,
      scope: "base"
    }
  ]
  @children Map.new(@components, &{&1.instance, &1.child})
  @evaluation "01940000-0000-7000-8000-000000000008"
  @line "01940000-0000-7000-8000-000000000009"
  @subscription "01940000-0000-7000-8000-000000000010"
  @set "01940000-0000-7000-8000-000000000011"
  @boundary ~U[2026-01-01 00:00:00.123400Z]

  defp target(scope) do
    descriptors =
      for c <- @components do
        %{
          "component_key" => c.instance,
          "kind" => "membership_access",
          "scope_key" => scope <> "." <> c.scope,
          "valid_from_at" => DateTime.to_iso8601(@boundary),
          "valid_until_at" => nil
        }
      end

    {:ok, target} = MembershipAllocationFingerprint.target(@subscription, @boundary, descriptors)
    target
  end

  def occurrence do
    definitions =
      for c <- @components do
        %{
          definition_key: c.definition,
          gross_minor: c.gross,
          discount_eligibility_key: "member",
          tax_treatment_key: "STANDARD"
        }
      end

    mappings =
      for c <- @components do
        %MembershipOccurrence.Mapping{
          component_instance_id: c.instance,
          offer_component_id: c.offer,
          evaluation_line_id: @evaluation,
          order_line_item_id: @line
        }
      end

    %MembershipOccurrence{
      order_id: @order,
      occurrence_key: @occurrence,
      offer_revision_id: @revision,
      offer_fingerprint:
        MembershipOfferRevision.Fingerprint.compute("JC274", 1, "USD", definitions),
      target_fingerprint: target("fixture"),
      allocation_rule_version: "v1",
      mappings: mappings
    }
  end

  def submit!(proposal) do
    case Facade.accept_complete_for_system([proposal]) do
      {:ok, result} -> {:ok, result}
      {:error, _} -> Repo.rollback(:acceptance_denied)
    end
  end

  # Only the private proof file contains the synthetic persistence path.
  # No rate, mode, storage identity or function is accepted from Ash.
  def accept_complete(proposal, {backend, _}, :read_write) do
    if proposal == occurrence() do
      case construct!(:commit, backend, @rate, :fixed) do
        :staged -> {:ok, %{status: :staged}}
        {:replay, evidence} -> {:ok, %{status: :replay, evidence: evidence}}
      end
    else
      {:error, Forbidden.exception([])}
    end
  end

  def accept_complete(proposal, {backend, _}, :read_only) do
    case MembershipTransactionProof.replay!(backend, proposal) do
      {:replay, evidence} -> {:ok, %{status: :replay, evidence: evidence}}
      :conflict -> {:ok, %{status: :conflict}}
      :new -> {:ok, %{status: :missing}}
      {:error, _} -> Repo.rollback(:replay_failed)
    end
  end

  def construct!(mode, backend, rate_id, rate_code) do
    case batch!(mode, backend, [{occurrence(), @set, @children}], rate_id, rate_code) do
      {:staged, [{header, rows}]} ->
        verify_rows!(header, rows)
        :staged

      {:replay, evidence} = replay when mode == :commit ->
        verify_replay!(evidence)
        replay
    end
  end

  defp verify_replay!([{%{id: @set} = header, rows}]) do
    verify_rows!(header, rows)
    @children = Map.new(rows, &{&1.component_instance_id, &1.id})
  end

  defp verify_rows!(header, rows) do
    %{
      order_id: @order,
      offer_revision_id: @revision,
      occurrence_key: @occurrence,
      currency: "USD",
      allocation_rule_version: "v1",
      tax_context: %{"tax_enabled" => true, "lines" => [%{"tax_minor" => tax}]}
    } = header

    true = length(rows) == length(@components)
    expected = Map.new(@components, &{&1.instance, {&1.offer, &1.gross}})

    ^expected =
      Map.new(rows, fn row ->
        %{order_line_item_id: @line, evaluation_line_id: @evaluation, discount_minor: 0} = row
        true = row.gross_minor == row.net_minor
        {row.component_instance_id, {row.offer_component_id, row.net_minor}}
      end)

    ^tax = Enum.sum_by(rows, & &1.tax_minor)
  end

  # Only TEST calls this with multiple entries. The protected command above
  # fixes the single occurrence and all storage identities.
  def batch!(mode, backend, entries, rate_id, rate_code) do
    occurrences = Enum.map(entries, &elem(&1, 0))

    case MembershipTransactionProof.stage_batch!(occurrences, rate_id, rate_code) do
      {:prepared, prepared} ->
        sets =
          Enum.zip_with(entries, prepared, fn {_, set, children}, {header, rows} ->
            persist!(mode, backend, set, children, header, rows)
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

      :conflict ->
        Repo.rollback(:conflict)

      {:replay, _} = replay ->
        replay
    end
  end

  defp persist!(mode, backend, set, children, h, rows) do
    true = map_size(children) == length(rows)
    frozen = h.tax_context
    # The negative fixture changes only a header field checked by the deferred tax trigger.
    tax = if mode == :deferred, do: Map.put(frozen, "tax_enabled", false), else: frozen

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
          tax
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
        ) ++ [row.gross_minor, row.discount_minor, row.net_minor, row.tax_minor]
      )
  rescue
    error in Postgrex.Error ->
      if error.connection_id == backend and error.postgres[:pg_code] == "55P03" do
        Process.put(:child_lock_timeout, true)
      end

      reraise error, __STACKTRACE__
  end

  def replay! do
    p = occurrence()
    {:ok, %{status: :replay, evidence: evidence}} = submit!(p)
    verify_replay!(evidence)

    {:ok, %{status: :replay, evidence: ^evidence}} =
      submit!(%{p | mappings: Enum.reverse(p.mappings)})

    {:ok, %{status: :conflict}} = submit!(%{p | target_fingerprint: target("changed")})

    [first, second | rest] = p.mappings

    swapped = [
      %{first | offer_component_id: second.offer_component_id},
      %{second | offer_component_id: first.offer_component_id} | rest
    ]

    {:ok, %{status: :conflict}} = submit!(%{p | mappings: swapped})
    {:ok, %{status: :conflict}} = submit!(%{p | mappings: [second | rest]})
    changed = Enum.map(p.mappings, &%{&1 | evaluation_line_id: @prefix <> "13"})
    {:ok, %{status: :conflict}} = submit!(%{p | mappings: changed})
    {:ok, %{status: :missing}} = submit!(%{p | order_id: "01940000-0000-7000-8000-000000000014"})
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
end
