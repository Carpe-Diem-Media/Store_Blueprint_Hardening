# Fixed DEV/TEST occurrence only. No application entrypoint or external proposal.
defmodule CommitProof do
  alias Ash.Error.Forbidden
  alias Store.MembershipTransactionProof

  alias Store.Orders.{
    Facade,
    MembershipAllocationFingerprint,
    MembershipAllocationWriter,
    MembershipOccurrence
  }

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

  # Only the private proof file admits the fixed synthetic proposal.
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
        verify_rows!(header, rows, mode == :commit)
        :staged

      {:replay, evidence} = replay when mode == :commit ->
        verify_replay!(evidence)
        replay
    end
  end

  defp verify_replay!([{%{id: @set} = header, rows}]) do
    verify_rows!(header, rows, true)
    @children = Map.new(rows, &{&1.component_instance_id, &1.id})
  end

  defp verify_rows!(header, rows, expected_enabled) do
    %{
      order_id: @order,
      offer_revision_id: @revision,
      occurrence_key: @occurrence,
      currency: "USD",
      allocation_rule_version: "v1",
      tax_context: %{"tax_enabled" => ^expected_enabled, "lines" => [%{"tax_minor" => tax}]}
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

    result = MembershipTransactionProof.stage_batch!(occurrences, rate_id, rate_code)
    ref = make_ref()

    :ok =
      :telemetry.attach(
        ref,
        [:store, :repo, :query],
        &__MODULE__.observe_child/4,
        {self(), backend}
      )

    try do
      MembershipAllocationWriter.finish!(backend, entries, fixture_result(mode, result))
    after
      :telemetry.detach(ref)
    end
  end

  defp fixture_result(:commit, result), do: result

  # Only the deferred control corrupts the frozen evidence before COMMIT.
  defp fixture_result(:deferred, {:prepared, [{header, rows}]}) do
    {:prepared, [{put_in(header.tax_context["tax_enabled"], false), rows}]}
  end

  @doc false
  def observe_child(
        _,
        _,
        %{
          options: [operation: :insert_membership_child],
          result: {:error, %Postgrex.Error{connection_id: backend, postgres: %{pg_code: "55P03"}}}
        },
        {owner, backend}
      )
      when owner == self() do
    Process.put(:child_lock_timeout, true)
  end

  def observe_child(_, _, _, _), do: :ok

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
end
