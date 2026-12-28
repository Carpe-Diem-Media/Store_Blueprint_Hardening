defmodule Store.Orders.MembershipAcceptanceLockTest do
  use Store.DataCase, async: false

  alias Store.Orders.{MembershipAcceptanceLock, MembershipOccurrence, Order}
  alias Store.Orders.MembershipOccurrence.Mapping
  alias Store.Support.ID.UUIDv7

  test "validates proposal batches and acquires the real manifest lock" do
    order =
      Order
      |> Ash.Changeset.for_create(:create, %{
        order_ref: "LOCK#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    id = UUIDv7.generate()
    component = UUIDv7.generate()
    sql!("UPDATE orders SET currency_code='USD' WHERE id=$1", [dump(order.id)])

    sql!(
      "INSERT INTO membership_offer_revisions (id,offer_key,revision,currency) VALUES ($1,$2,1,'USD')",
      [dump(id), id]
    )

    sql!(
      "INSERT INTO membership_offer_revision_components (id,revision_id,definition_key,gross_minor,discount_eligibility_key,tax_treatment_key) VALUES ($1,$2,$3,100,'member','STANDARD')",
      [dump(component), dump(id), dump(UUIDv7.generate())]
    )

    sql!(
      "UPDATE membership_offer_revisions SET status='accepted', accepted_at=now(), fingerprint=membership_offer_revision_manifest_fingerprint(id) WHERE id=$1",
      [dump(id)]
    )

    %{rows: [[fingerprint]]} =
      sql!("SELECT fingerprint FROM membership_offer_revisions WHERE id=$1", [dump(id)])

    p = %MembershipOccurrence{
      order_id: order.id,
      occurrence_key: UUIDv7.generate(),
      offer_revision_id: id,
      offer_fingerprint: fingerprint,
      target_fingerprint: String.duplicate("a", 64),
      allocation_rule_version: "v1",
      mappings: [
        %Mapping{
          offer_component_id: component,
          component_instance_id: UUIDv7.generate(),
          evaluation_line_id: UUIDv7.generate(),
          order_line_item_id: UUIDv7.generate()
        }
      ]
    }

    assert {:ok, :conflict} =
             Repo.transaction(fn ->
               Store.MembershipTransactionProof.budgets!()
               %{rows: [[backend]]} = sql!("SELECT pg_backend_pid()", [])

               assert {:error, :invalid_membership_occurrence} =
                        MembershipAcceptanceLock.classify_for_system([], backend)

               assert {:error, :invalid_membership_occurrence} =
                        MembershipAcceptanceLock.classify_for_system([p, p], backend)

               assert :fresh = MembershipAcceptanceLock.classify_for_system([p], backend)

               sql!(
                 "INSERT INTO order_line_component_allocation_sets (id,order_id,offer_revision_id,occurrence_key,target_fingerprint,allocation_fingerprint,pricing_fingerprint,allocation_rule_version,currency,tax_context,accepted_at) VALUES ($1,$2,$3,$4,'target','allocation','pricing','v1','USD','{}',NULL)",
                 [dump(UUIDv7.generate()), dump(order.id), dump(id), dump(p.occurrence_key)]
               )

               MembershipAcceptanceLock.classify_for_system([p], backend)
             end)
  end

  defp dump(id), do: Ecto.UUID.dump!(id)
  defp sql!(sql, params), do: Repo.query!(sql, params)
end
