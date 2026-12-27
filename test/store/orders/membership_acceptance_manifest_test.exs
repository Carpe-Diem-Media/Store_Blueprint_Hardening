defmodule Store.Orders.MembershipAcceptanceManifestTest do
  use Store.DataCase, async: false

  alias Ecto.Adapters.SQL
  alias Store.Orders.{MembershipAcceptanceManifest, Order}
  alias Store.Orders.MembershipAcceptanceManifest.Proposal
  alias Store.Support.ID.UUIDv7

  setup do
    order =
      Order
      |> Ash.Changeset.for_create(:create, %{
        order_ref: "MAN#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    sql!("UPDATE orders SET currency_code='USD' WHERE id=$1", [dump(order.id)])
    %{order: order.id}
  end

  test "unions header, marked and proposed identities and ignores legacy and other orders", %{
    order: order
  } do
    Repo.transaction(fn ->
      a = revision!()
      b = revision!()
      c = revision!()
      x = UUIDv7.generate()
      y = UUIDv7.generate()
      z = UUIDv7.generate()
      line!(order, a.id, x, 1)
      header!(order, b.id, y)
      line!(order, nil, nil, 2)

      other =
        Order
        |> Ash.Changeset.for_create(:create, %{
          order_ref: "OTHER#{System.unique_integer([:positive])}"
        })
        |> Ash.create!(domain: Store.Orders, authorize?: false)

      line!(other.id, a.id, UUIDv7.generate(), 1)
      proposal = proposal(order, c, z)
      assert {:ok, manifest} = MembershipAcceptanceManifest.derive(order, [proposal])
      assert manifest.persisted_bindings == %{x => a.id, y => b.id}
      assert manifest.bindings == %{x => a.id, y => b.id, z => c.id}
      assert manifest.revision_ids == Enum.sort_by([a.id, b.id, c.id], &Ecto.UUID.dump!/1)
      assert :ok = MembershipAcceptanceManifest.recheck(manifest)
    end)
  end

  test "accepts 17 distinct revisions and deduplicates shared revisions", %{order: order} do
    Repo.transaction(fn ->
      revisions = for _ <- 1..17, do: revision!()
      proposals = Enum.map(revisions, &proposal(order, &1, UUIDv7.generate()))
      proposals = [proposal(order, hd(revisions), UUIDv7.generate()) | proposals]
      assert {:ok, manifest} = MembershipAcceptanceManifest.derive(order, proposals)

      assert manifest.revision_ids ==
               revisions |> Enum.map(& &1.id) |> Enum.sort_by(&Ecto.UUID.dump!/1)
    end)
  end

  test "rejects invalid identities, unaccepted revisions, conflicts, omissions and fingerprints",
       %{order: order} do
    Repo.transaction(fn ->
      a = revision!()
      b = revision!()
      occurrence = UUIDv7.generate()
      p = proposal(order, a, occurrence)

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [%{p | order_id: UUIDv7.generate()}])

      assert {:error, _} = MembershipAcceptanceManifest.derive(order, [])
      assert {:error, _} = MembershipAcceptanceManifest.derive(UUIDv7.generate(), [p])
      assert {:error, _} = MembershipAcceptanceManifest.derive(order, [p, p])

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [
                 %{p | offer_fingerprint: String.duplicate("0", 64)}
               ])

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [
                 %{p | offer_revision_id: UUIDv7.generate()}
               ])

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [
                 %{p | occurrence_key: "aaaaaaaa-aaaa-7aaa-8aaa-AAAAAAAAAAAA"}
               ])

      draft = revision!("draft")

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [proposal(order, draft, occurrence)])

      rejected = revision!("rejected")

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [proposal(order, rejected, occurrence)])

      line!(order, a.id, occurrence, 1)

      assert {:error, _} =
               MembershipAcceptanceManifest.derive(order, [proposal(order, b, occurrence)])

      assert {:ok, manifest} = MembershipAcceptanceManifest.derive(order, [])
      line!(order, b.id, UUIDv7.generate(), 2)

      assert {:error, :stale_membership_acceptance_manifest} =
               MembershipAcceptanceManifest.recheck(manifest)
    end)
  end

  test "enforces the per-occurrence line limit and currency", %{order: order} do
    Repo.transaction(fn ->
      revision = revision!()
      occurrence = UUIDv7.generate()
      for number <- 1..16, do: line!(order, revision.id, occurrence, number)
      assert {:ok, _} = MembershipAcceptanceManifest.derive(order, [])
      line!(order, revision.id, occurrence, 17)
      assert {:error, _} = MembershipAcceptanceManifest.derive(order, [])
      Repo.rollback(:fixture_cleanup)
    end)

    Repo.transaction(fn ->
      revision = revision!()
      occurrence = UUIDv7.generate()
      line!(order, revision.id, occurrence, 1)
      sql!("UPDATE orders SET currency_code='EUR' WHERE id=$1", [dump(order)])
      assert {:error, _} = MembershipAcceptanceManifest.derive(order, [])
    end)
  end

  test "recheck detects a header added to an existing marked occurrence", %{order: order} do
    Repo.transaction(fn ->
      revision = revision!()
      occurrence = UUIDv7.generate()
      line!(order, revision.id, occurrence, 1)
      assert {:ok, manifest} = MembershipAcceptanceManifest.derive(order, [])
      header!(order, revision.id, occurrence)

      assert {:error, :stale_membership_acceptance_manifest} =
               MembershipAcceptanceManifest.recheck(manifest)
    end)
  end

  test "recheck detects a newly persisted occurrence already present in proposals", %{
    order: order
  } do
    Repo.transaction(fn ->
      revision = revision!()
      occurrence = UUIDv7.generate()

      assert {:ok, manifest} =
               MembershipAcceptanceManifest.derive(order, [proposal(order, revision, occurrence)])

      line!(order, revision.id, occurrence, 1)

      assert {:error, :stale_membership_acceptance_manifest} =
               MembershipAcceptanceManifest.recheck(manifest)
    end)
  end

  defp revision!(status \\ "accepted") do
    id = UUIDv7.generate()

    sql!(
      "INSERT INTO membership_offer_revisions (id,offer_key,revision,currency) VALUES ($1,$2,1,'USD')",
      [dump(id), id]
    )

    if status == "accepted" do
      sql!(
        "INSERT INTO membership_offer_revision_components (id,revision_id,definition_key,gross_minor,discount_eligibility_key,tax_treatment_key) VALUES ($1,$2,$3,100,'member','STANDARD')",
        [dump(UUIDv7.generate()), dump(id), dump(UUIDv7.generate())]
      )

      sql!(
        "UPDATE membership_offer_revisions SET status='accepted', accepted_at=now(), fingerprint=membership_offer_revision_manifest_fingerprint(id) WHERE id=$1",
        [dump(id)]
      )
    end

    if status == "rejected",
      do: sql!("UPDATE membership_offer_revisions SET status='rejected' WHERE id=$1", [dump(id)])

    %{rows: [[fingerprint]]} =
      sql!("SELECT fingerprint FROM membership_offer_revisions WHERE id=$1", [dump(id)])

    %{id: id, fingerprint: fingerprint || String.duplicate("0", 64)}
  end

  defp proposal(order, revision, occurrence),
    do: %Proposal{
      order_id: order,
      occurrence_key: occurrence,
      offer_revision_id: revision.id,
      offer_fingerprint: revision.fingerprint
    }

  defp line!(order, revision, occurrence, number) do
    sql!(
      "INSERT INTO order_line_items (id,order_id,line_no,currency,quantity,unit_price_minor,line_total_minor,sku_snapshot,product_title_snapshot,discount_allocated_minor,net_line_total_minor,tax_minor,membership_offer_revision_id_snapshot,membership_occurrence_key_snapshot,inserted_at,updated_at) VALUES ($1,$2,$3,'USD',1,100,100,'SKU','Item',0,100,0,$4,$5,now(),now())",
      [dump(UUIDv7.generate()), dump(order), number, maybe_dump(revision), maybe_dump(occurrence)]
    )
  end

  defp header!(order, revision, occurrence) do
    sql!(
      "INSERT INTO order_line_component_allocation_sets (id,order_id,offer_revision_id,occurrence_key,target_fingerprint,allocation_fingerprint,pricing_fingerprint,allocation_rule_version,currency,tax_context,accepted_at) VALUES ($1,$2,$3,$4,'target','allocation','pricing','v1','USD','{}',NULL)",
      [dump(UUIDv7.generate()), dump(order), dump(revision), dump(occurrence)]
    )
  end

  defp maybe_dump(nil), do: nil
  defp maybe_dump(id), do: dump(id)
  defp dump(id), do: Ecto.UUID.dump!(id)
  defp sql!(query, params), do: SQL.query!(Store.Repo, query, params)
end
