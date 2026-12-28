defmodule Store.Orders.MembershipAcceptCompleteTest do
  use Store.DataCase, async: false

  alias Ash.Resource.Info
  alias Store.Orders.{Facade, MembershipOccurrence, OrderLineComponentAllocationSet}
  alias Store.Orders.MembershipOccurrence.Mapping
  alias Store.Support.ID.UUIDv7

  test "accept_complete is the sole private generic mutation with typed occurrences" do
    actions = Info.actions(OrderLineComponentAllocationSet)

    assert [%{name: :accept_complete, type: :action, public?: false} = action] =
             Enum.reject(actions, &(&1.type == :read))

    assert [%{name: :occurrences, type: {:array, Ash.Type.Struct}, constraints: constraints}] =
             action.arguments

    assert constraints[:items][:instance_of] == MembershipOccurrence
  end

  test "the facade rejects extra evidence before Ash casts its arguments" do
    p = occurrence()
    [mapping] = p.mappings

    for proposal <- [
          Map.from_struct(p),
          Map.put(p, :tax_context, %{}),
          %{p | mappings: [Map.put(mapping, :gross_minor, 1)]}
        ] do
      assert {:error, :invalid_membership_occurrence} =
               Facade.accept_complete_for_system([proposal])
    end
  end

  test "ordinary TEST login cannot accept through facade or forged Ash invocation" do
    occurrence = occurrence()
    assert :ok = MembershipOccurrence.validate(occurrence)

    assert_no_dml(fn ->
      assert {:error, %Ash.Error.Forbidden{}} = Facade.accept_complete_for_system([occurrence])
    end)

    assert_no_dml(fn ->
      input =
        Ash.ActionInput.for_action(
          OrderLineComponentAllocationSet,
          :accept_complete,
          %{occurrences: [occurrence]},
          domain: Store.Orders
        )

      assert {:error, %Ash.Error.Forbidden{}} =
               Ash.run_action(input, domain: Store.Orders, authorize?: true)
    end)

    for options <- [
          [actor: %{system?: true}, context: %{system?: true}, authorize?: true],
          [actor: %{system?: true}, context: %{system?: true}, authorize?: false]
        ] do
      assert_no_dml(fn ->
        input =
          Ash.ActionInput.for_action(
            OrderLineComponentAllocationSet,
            :accept_complete,
            %{occurrences: [occurrence]},
            Keyword.merge([domain: Store.Orders], Keyword.take(options, [:actor, :context]))
          )

        run_options = options |> Keyword.delete(:context) |> Keyword.put(:domain, Store.Orders)
        assert {:error, %Ash.Error.Forbidden{}} = Ash.run_action(input, run_options)
      end)
    end
  end

  defp occurrence do
    %MembershipOccurrence{
      order_id: UUIDv7.generate(),
      occurrence_key: UUIDv7.generate(),
      offer_revision_id: UUIDv7.generate(),
      offer_fingerprint: String.duplicate("a", 64),
      target_fingerprint: String.duplicate("b", 64),
      allocation_rule_version: "v1",
      mappings: [
        %Mapping{
          offer_component_id: UUIDv7.generate(),
          component_instance_id: UUIDv7.generate(),
          evaluation_line_id: UUIDv7.generate(),
          order_line_item_id: UUIDv7.generate()
        }
      ]
    }
  end

  defp assert_no_dml(fun) do
    ref = make_ref()
    handler = "membership-accept-#{inspect(ref)}"

    :ok =
      :telemetry.attach(
        handler,
        [:store, :repo, :query],
        &__MODULE__.capture_query/4,
        {self(), ref}
      )

    try do
      fun.()
      refute_received {^ref, :dml}
    after
      :telemetry.detach(handler)
    end
  end

  def capture_query(_event, _measurements, %{query: query}, {pid, ref}) do
    if Regex.match?(~r/\b(INSERT|UPDATE|DELETE|MERGE|TRUNCATE)\b/i, query),
      do: send(pid, {ref, :dml})
  end

  def capture_query(_, _, _, _), do: :ok
end
