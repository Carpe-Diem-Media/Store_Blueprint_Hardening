defmodule Store.Orders.MembershipAllocationFingerprintTest do
  use ExUnit.Case, async: true

  alias Store.Orders.MembershipAllocationFingerprint, as: Fingerprint
  alias Store.Subscriptions.CompositionSnapshot

  @ids for n <- 1..8,
           do: "00000000-0000-7000-8000-#{String.pad_leading(Integer.to_string(n), 12, "0")}"
  @component %{
    "component_key" => Enum.at(@ids, 3),
    "kind" => "membership_access",
    "scope_key" => "member",
    "valid_from_at" => "2026-01-01T00:00:00Z",
    "valid_until_at" => nil
  }
  @time ~U[2026-01-01 00:00:00.123456Z]

  test "target freezes the validated v2 descriptor without source version" do
    [subscription | _] = @ids

    descriptor = [
      {uuid(@component["component_key"]), "membership_access", "member",
       DateTime.to_unix(~U[2026-01-01 00:00:00Z], :microsecond), nil}
    ]

    assert {:ok, ^descriptor} =
             CompositionSnapshot.validated_v2_component_descriptor([@component])

    expected =
      digest(
        {:membership_allocation_target, 1, uuid(subscription),
         DateTime.to_unix(@time, :microsecond), descriptor}
      )

    assert {:ok, ^expected} = Fingerprint.target(subscription, @time, [@component])

    first = %{
      format_version: 2,
      subscription_id: subscription,
      source_version: 1,
      components: [@component]
    }

    second = %{first | source_version: 2}
    refute CompositionSnapshot.fingerprint(first) == CompositionSnapshot.fingerprint(second)
    assert {:ok, ^expected} = Fingerprint.target(subscription, @time, second.components)

    assert {:ok, different} =
             Fingerprint.target(subscription, @time, [%{@component | "scope_key" => "other"}])

    refute expected == different

    assert {:error, :invalid_target} =
             Fingerprint.target(subscription, @time, [Map.delete(@component, "kind")])
  end

  test "allocation freezes the header and binary sorted mapping, excluding persistence metadata" do
    [order, occurrence, offer, instance, component, evaluation, line, other] = @ids

    header = %{
      order_id: order,
      occurrence_key: occurrence,
      offer_revision_id: offer,
      offer_fingerprint: String.duplicate("a", 64),
      target_fingerprint: String.duplicate("b", 64),
      allocation_rule_version: "v1",
      currency: "ZAR"
    }

    row = %{
      component_instance_id: instance,
      offer_component_id: component,
      evaluation_line_id: evaluation,
      order_line_item_id: line,
      gross_minor: 100,
      discount_minor: 10,
      net_minor: 90,
      tax_minor: 5
    }

    other_row = %{row | component_instance_id: other}

    descriptor = fn r ->
      {uuid(r.component_instance_id), uuid(r.offer_component_id), uuid(r.evaluation_line_id),
       uuid(r.order_line_item_id), r.gross_minor, r.discount_minor, r.net_minor, r.tax_minor}
    end

    expected =
      digest(
        {:membership_allocation, 1, uuid(order), uuid(occurrence), uuid(offer),
         header.offer_fingerprint, header.target_fingerprint, "v1", "ZAR",
         Enum.sort([descriptor.(row), descriptor.(other_row)])}
      )

    assert {:ok, ^expected} = Fingerprint.allocation(header, [other_row, row])

    assert {:ok, ^expected} =
             Fingerprint.allocation(Map.put(header, :pricing_fingerprint, "separate"), [
               Map.put(row, :id, other),
               other_row
             ])

    assert {:ok, changed} =
             Fingerprint.allocation(header, [%{row | order_line_item_id: other}, other_row])

    refute changed == expected

    assert {:ok, changed_target} =
             Fingerprint.allocation(%{header | target_fingerprint: String.duplicate("c", 64)}, [
               row,
               other_row
             ])

    refute changed_target == expected

    assert {:error, :invalid_allocation} =
             Fingerprint.allocation(header, [%{row | tax_minor: -1}])
  end

  defp uuid(id), do: Ecto.UUID.dump!(id)

  defp digest(term),
    do:
      :crypto.hash(:sha256, :erlang.term_to_binary(term, [:deterministic]))
      |> Base.encode16(case: :lower)
end
