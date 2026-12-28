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
  @component "01940000-0000-7000-8000-000000000005"
  @definition "01940000-0000-7000-8000-000000000006"
  @instance "01940000-0000-7000-8000-000000000007"
  @evaluation "01940000-0000-7000-8000-000000000008"
  @line "01940000-0000-7000-8000-000000000009"
  @subscription "01940000-0000-7000-8000-000000000010"
  @set "01940000-0000-7000-8000-000000000011"
  @child "01940000-0000-7000-8000-000000000012"
  @boundary ~U[2026-01-01 00:00:00.123400Z]

  defp target(scope) do
    component = %{
      "component_key" => @instance,
      "kind" => "membership_access",
      "scope_key" => scope,
      "valid_from_at" => DateTime.to_iso8601(@boundary),
      "valid_until_at" => nil
    }

    {:ok, target} = MembershipAllocationFingerprint.target(@subscription, @boundary, [component])
    target
  end

  defp definition do
    %{
      id: @component,
      revision_id: @revision,
      definition_key: @definition,
      gross_minor: 100,
      discount_eligibility_key: "member",
      tax_treatment_key: "STANDARD"
    }
  end

  def occurrence do
    %MembershipOccurrence{
      order_id: @order,
      occurrence_key: @occurrence,
      offer_revision_id: @revision,
      offer_fingerprint:
        MembershipOfferRevision.Fingerprint.compute("JC274", 1, "USD", [definition()]),
      target_fingerprint: target("fixture"),
      allocation_rule_version: "v1",
      mappings: [
        %MembershipOccurrence.Mapping{
          component_instance_id: @instance,
          offer_component_id: @component,
          evaluation_line_id: @evaluation,
          order_line_item_id: @line
        }
      ]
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
    case batch!(mode, backend, [{occurrence(), @set, @child}], rate_id, rate_code) do
      {:staged, [{h, row}]} -> verify_staged!(h, row)
      {:replay, [{%{id: @set}, [%{id: @child}]}]} = replay when mode == :commit -> replay
    end
  end

  defp verify_staged!(h, row) do
    %{
      order_id: @order,
      offer_revision_id: @revision,
      occurrence_key: @occurrence,
      currency: "USD",
      allocation_rule_version: "v1",
      tax_context: %{"tax_enabled" => true, "lines" => [%{"tax_minor" => tax}]}
    } = h

    %{
      order_line_item_id: @line,
      offer_component_id: @component,
      component_instance_id: @instance,
      evaluation_line_id: @evaluation,
      gross_minor: 100,
      discount_minor: 0,
      net_minor: 100,
      tax_minor: ^tax
    } = row

    :staged
  end

  # Only TEST calls this with multiple entries. The protected command above
  # fixes the single occurrence and all storage identities.
  def batch!(mode, backend, entries, rate_id, rate_code) do
    occurrences = Enum.map(entries, &elem(&1, 0))

    case MembershipTransactionProof.stage_batch!(occurrences, rate_id, rate_code) do
      {:prepared, prepared} ->
        sets =
          Enum.zip_with(entries, prepared, fn {_, set, child}, {header, row} ->
            persist!(mode, backend, set, child, header, row)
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

  defp persist!(mode, backend, set, child, h, row) do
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

    insert_child!(backend, set, child, row)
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
    {:ok, %{status: :replay, evidence: [{%{id: @set}, [%{id: @child}]}]}} = submit!(p)
    {:ok, %{status: :conflict}} = submit!(%{p | target_fingerprint: target("changed")})

    [mapping] = p.mappings
    changed = %{mapping | evaluation_line_id: "01940000-0000-7000-8000-000000000013"}
    {:ok, %{status: :conflict}} = submit!(%{p | mappings: [changed]})
    {:ok, %{status: :missing}} = submit!(%{p | order_id: "01940000-0000-7000-8000-000000000014"})
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
end
