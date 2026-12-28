defmodule Store.Orders.MembershipFullChargeTest do
  use ExUnit.Case, async: true

  alias Store.Orders.MembershipAllocationFingerprint, as: Fingerprint
  alias Store.Orders.MembershipFullCharge, as: FullCharge
  alias Store.Orders.MembershipOccurrence
  alias Store.Orders.MembershipOccurrence.Mapping

  @ids for n <- 1..20,
           do: "00000000-0000-7000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"
  @time ~U[2026-01-01 00:00:00.123456Z]

  defp charge do
    [subscription, order, occurrence, offer | ids] = @ids

    [instance1, instance2, component1, component2, evaluation1, evaluation2, line1, line2 | _] =
      ids

    components =
      for instance <- [instance1, instance2] do
        %{
          "component_key" => instance,
          "kind" => "membership_access",
          "scope_key" => "member",
          "valid_from_at" => "2026-01-01T00:00:00Z",
          "valid_until_at" => nil
        }
      end

    mappings = [
      %Mapping{
        offer_component_id: component1,
        component_instance_id: instance1,
        evaluation_line_id: evaluation1,
        order_line_item_id: line1
      },
      %Mapping{
        offer_component_id: component2,
        component_instance_id: instance2,
        evaluation_line_id: evaluation2,
        order_line_item_id: line2
      }
    ]

    %FullCharge{
      subscription_id: subscription,
      effective_at: @time,
      components: components,
      order_id: order,
      occurrence_key: occurrence,
      offer_revision_id: offer,
      offer_fingerprint: String.duplicate("a", 64),
      mappings: mappings
    }
  end

  test "builds an occurrence with the existing target digest and complete unordered mappings" do
    input = charge()
    assert {:ok, target} = Fingerprint.target(input.subscription_id, @time, input.components)
    assert {:ok, occurrence} = FullCharge.to_occurrence(input)

    assert %MembershipOccurrence{target_fingerprint: ^target, allocation_rule_version: "v1"} =
             occurrence

    assert Map.take(occurrence, [
             :order_id,
             :occurrence_key,
             :offer_revision_id,
             :offer_fingerprint
           ]) ==
             Map.take(input, [:order_id, :occurrence_key, :offer_revision_id, :offer_fingerprint])

    assert MapSet.new(occurrence.mappings) == MapSet.new(input.mappings)
    assert :ok = MembershipOccurrence.validate(occurrence)

    for reordered <- [
          %{input | components: Enum.reverse(input.components)},
          %{input | mappings: Enum.reverse(input.mappings)}
        ] do
      assert {:ok, result} = FullCharge.to_occurrence(reordered)
      assert result.target_fingerprint == target
      assert MapSet.new(result.mappings) == MapSet.new(input.mappings)
    end
  end

  test "target depends on subscription and exact UTC boundary, not offer or mapping" do
    input = charge()
    assert {:ok, original} = FullCharge.to_occurrence(input)
    [first, second] = input.mappings

    for changed <- [
          %{input | offer_revision_id: Enum.at(@ids, 12)},
          %{input | offer_fingerprint: String.duplicate("b", 64)},
          %{input | mappings: [%{first | order_line_item_id: Enum.at(@ids, 13)}, second]}
        ] do
      assert {:ok, occurrence} = FullCharge.to_occurrence(changed)
      assert occurrence.target_fingerprint == original.target_fingerprint
    end

    for changed <- [
          %{input | subscription_id: Enum.at(@ids, 14)},
          %{input | effective_at: DateTime.add(@time, 1, :microsecond)}
        ] do
      assert {:ok, occurrence} = FullCharge.to_occurrence(changed)

      assert {:ok, expected} =
               Fingerprint.target(
                 changed.subscription_id,
                 changed.effective_at,
                 changed.components
               )

      assert occurrence.target_fingerprint == expected
      refute occurrence.target_fingerprint == original.target_fingerprint
    end
  end

  test "rejects empty, incomplete, duplicate, extra and foreign instance coverage" do
    input = charge()
    [first, second] = input.mappings
    foreign = %{second | component_instance_id: Enum.at(@ids, 15)}

    extra = %{foreign | offer_component_id: Enum.at(@ids, 16)}
    {:ok, occurrence} = FullCharge.to_occurrence(input)
    assert :ok = MembershipOccurrence.validate(%{occurrence | mappings: [first, second, extra]})

    for invalid <- [
          %{input | components: [], mappings: []},
          %{input | components: [hd(input.components), hd(input.components)]},
          %{input | mappings: [first]},
          %{input | mappings: [first, first]},
          %{input | mappings: [first, second, extra]},
          %{input | mappings: [first, foreign]},
          %{input | components: [hd(input.components)]}
        ] do
      assert {:error, :invalid_membership_full_charge} = FullCharge.to_occurrence(invalid)
    end
  end

  test "rejects invalid descriptors, occurrence fields and supplied derived values" do
    input = charge()
    [first, second] = input.components

    for invalid <- [
          %{input | components: [Map.delete(first, "kind"), second]},
          %{input | components: [Map.put(first, "price_minor", 100), second]},
          %{input | effective_at: ~N[2026-01-01 00:00:00]},
          %{input | subscription_id: "invalid"},
          %{input | offer_fingerprint: "invalid"},
          %{
            input
            | mappings: [
                Map.put(hd(input.mappings), :gross_minor, 100),
                List.last(input.mappings)
              ]
          },
          Map.put(input, :target_fingerprint, String.duplicate("b", 64)),
          Map.put(input, :gross_minor, 100),
          Map.from_struct(input)
        ] do
      assert {:error, :invalid_membership_full_charge} = FullCharge.to_occurrence(invalid)
    end
  end
end
