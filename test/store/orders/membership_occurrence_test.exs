defmodule Store.Orders.MembershipOccurrenceTest do
  use ExUnit.Case, async: false

  alias Ecto.Adapters.SQL.Sandbox
  alias Store.Orders.MembershipAllocationFingerprint
  alias Store.Orders.MembershipOccurrence, as: Occurrence
  alias Store.Orders.MembershipOccurrence.Mapping

  @ids for n <- 1..24,
           do: "00000000-0000-7000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"

  defp proposal do
    [order, occurrence, offer, component, instance, evaluation, line | _] = @ids

    %Occurrence{
      order_id: order,
      occurrence_key: occurrence,
      offer_revision_id: offer,
      offer_fingerprint: String.duplicate("a", 64),
      target_fingerprint: String.duplicate("b", 64),
      allocation_rule_version: "v1",
      mappings: [
        %Mapping{
          offer_component_id: component,
          component_instance_id: instance,
          evaluation_line_id: evaluation,
          order_line_item_id: line
        }
      ]
    }
  end

  test "requires exact typed fields, canonical identifiers, fingerprints and rule" do
    p = proposal()
    assert :ok = Occurrence.validate(p)

    for invalid <- [
          Map.put(p, :extra, true),
          Map.from_struct(p),
          %{p | order_id: String.upcase(p.order_id) <> "x"},
          %{p | offer_fingerprint: String.duplicate("A", 64)},
          %{p | allocation_rule_version: "v2"},
          %{p | mappings: []},
          %{p | mappings: [Map.put(hd(p.mappings), :extra, true)]}
        ] do
      assert {:error, :invalid_membership_occurrence} = Occurrence.validate(invalid)
    end
  end

  test "allows grouped components but rejects duplicate identities and split or merged lines" do
    p = proposal()
    [first] = p.mappings

    second = %{
      first
      | offer_component_id: Enum.at(@ids, 7),
        component_instance_id: Enum.at(@ids, 8)
    }

    assert :ok = Occurrence.validate(%{p | mappings: [first, second]})

    for bad <- [
          %{second | offer_component_id: first.offer_component_id},
          %{second | component_instance_id: first.component_instance_id},
          %{second | evaluation_line_id: Enum.at(@ids, 9)},
          %{second | order_line_item_id: Enum.at(@ids, 10)}
        ] do
      assert {:error, :invalid_membership_occurrence} =
               Occurrence.validate(%{p | mappings: [first, bad]})
    end

    assert {:error, :invalid_membership_occurrence} =
             Occurrence.validate(%{p | mappings: List.duplicate(first, 17)})
  end

  test "replay compares stored fingerprints and complete bindings without reevaluation" do
    p = proposal()
    mapping = hd(p.mappings) |> Map.from_struct()

    row =
      Map.merge(mapping, %{gross_minor: 100, discount_minor: 0, net_minor: 100, tax_minor: 15})

    set = %{
      order_id: p.order_id,
      occurrence_key: p.occurrence_key,
      offer_revision_id: p.offer_revision_id,
      target_fingerprint: p.target_fingerprint,
      allocation_rule_version: "v1",
      currency: "ZAR",
      accepted_at: "2026-01-01",
      source_adjustment_id: nil,
      source_eligibility_key: nil,
      source_rule_version: nil
    }

    {:ok, fingerprint} =
      MembershipAllocationFingerprint.allocation(
        Map.put(set, :offer_fingerprint, p.offer_fingerprint),
        [row]
      )

    set = Map.put(set, :allocation_fingerprint, fingerprint)

    check = fn proposal, header, rows ->
      Occurrence.replay_matches?(
        proposal,
        header,
        rows,
        p.offer_fingerprint,
        "accepted",
        ~U[2026-01-01 00:00:00Z]
      )
    end

    assert check.(p, set, [row])
    refute check.(%{p | target_fingerprint: String.duplicate("c", 64)}, set, [row])
    refute check.(p, set, [%{row | evaluation_line_id: Enum.at(@ids, 10)}])
    refute check.(p, set, [%{row | gross_minor: 101}])
    refute check.(p, set, [%{row | discount_minor: 1}])
    refute check.(p, %{set | accepted_at: nil}, [row])
  end

  test "requires a transaction and returns new for an absent occurrence" do
    assert {:error, :invalid_membership_occurrence} = Occurrence.resolve_for_system(proposal())
    :ok = Sandbox.checkout(Store.Repo)

    assert {:ok, :new} =
             Store.Repo.transaction(fn -> Occurrence.resolve_for_system(proposal()) end)
  end
end
