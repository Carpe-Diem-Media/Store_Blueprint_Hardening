defmodule Store.Orders.MembershipTaxEvaluationTest do
  use Store.DataCase, async: false

  alias Store.MembershipTransactionProof
  alias Store.Orders.MembershipAcceptanceManifest.Proposal
  alias Store.Orders.{MembershipTaxEvaluation, Order}
  alias Store.Pricing.{MembershipOfferRevision, MembershipOfferRevisionComponent, TaxRate}
  alias Store.Support.ID.UUIDv7

  @system %{system?: true}

  setup context do
    revision =
      MembershipOfferRevision
      |> Ash.Changeset.for_create(
        :create_draft,
        %{offer_key: "tax.#{UUIDv7.generate()}", revision: 1, currency: "USD"},
        context: @system
      )
      |> Ash.create!(domain: Store.Pricing, authorize?: false, context: @system)

    MembershipOfferRevisionComponent
    |> Ash.Changeset.for_create(
      :create_draft,
      %{
        revision_id: revision.id,
        definition_key: UUIDv7.generate(),
        gross_minor: 100,
        discount_eligibility_key: "member",
        tax_treatment_key: "STANDARD"
      },
      context: @system
    )
    |> Ash.create!(domain: Store.Pricing, authorize?: false, context: @system)

    {:ok, revision} = Store.Pricing.accept_membership_offer_revision_for_system(revision.id)

    order =
      Order
      |> Ash.Changeset.for_create(:create, %{
        order_ref: "ORD#{System.unique_integer([:positive])}"
      })
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    sql!(
      "UPDATE orders SET currency_code='USD', totals_finalized_at=now(), shipping_country_code='US', tax_as_of='2026-01-01T00:00:00Z' WHERE id=$1",
      [dump(order.id)]
    )

    rate =
      rate!(%{
        code: "ZERO#{System.unique_integer([:positive])}",
        country_code: "US",
        product_tax_category: "STANDARD",
        rate_basis_points: 0
      })

    occurrence = UUIDv7.generate()

    line =
      unless context[:defer_line],
        do: insert_line!(order.id, revision.id, occurrence, 1, rate, 0)

    %{
      order: order,
      revision: revision.id,
      fingerprint: revision.fingerprint,
      line_id: line,
      occurrence: occurrence,
      rate: rate
    }
  end

  @tag :defer_line
  test "routes manifest locking and tax evaluation through one rollback-only transaction", f do
    proposal = %Proposal{
      order_id: f.order.id,
      occurrence_key: f.occurrence,
      offer_revision_id: f.revision,
      offer_fingerprint: f.fingerprint
    }

    assert {:error, :proof_complete} =
             Repo.transaction(
               fn ->
                 MembershipTransactionProof.budgets!()

                 {:ok, _identity} =
                   MembershipTransactionProof.exercise!(proposal, f.rate.id, f.rate.code)

                 Repo.rollback(:proof_complete)
               end,
               mode: :savepoint
             )

    assert %{rows: [[0]]} =
             Repo.query!(
               "SELECT count(*) FROM order_line_items WHERE order_id = $1",
               [dump(f.order.id)],
               log: false
             )
  end

  defp insert_line!(order_id, revision, occurrence, number, rate, tax) do
    id = UUIDv7.generate()

    sql!(
      """
      INSERT INTO order_line_items
        (id, order_id, line_no, currency, quantity, unit_price_minor, line_total_minor,
         sku_snapshot, product_title_snapshot, discount_allocated_minor, net_line_total_minor,
         tax_category_snapshot, tax_rate_id_snapshot, tax_rate_code_snapshot, tax_rate_bps_snapshot,
         tax_minor, membership_offer_revision_id_snapshot, membership_occurrence_key_snapshot,
         inserted_at, updated_at)
      VALUES ($1,$2,$3,'USD',1,100,100,'SKU','Membership',0,100,$4,$5,$6,$7,$8,$9,$10,now(),now())
      """,
      [
        dump(id),
        dump(order_id),
        number,
        rate.product_tax_category,
        dump(rate.id),
        rate.code,
        rate.rate_basis_points,
        tax,
        dump(revision),
        dump(occurrence)
      ]
    )

    id
  end

  test "uses persisted zero rate with nil region and no shipping reads", f do
    ref = make_ref()
    handler = "membership-tax-#{inspect(ref)}"

    :telemetry.attach(
      handler,
      [:store, :repo, :query],
      fn _, _, metadata, pid -> if self() == pid, do: send(pid, {:query, metadata.query}) end,
      self()
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert {:ok, evidence} = evaluate(f.order.id, f.occurrence)
    assert evidence.region == nil

    assert [%{line_id: line, rate_id: rate, tax_minor: 0, source: %{starts_at: nil}}] =
             evidence.lines

    assert line == f.line_id and rate == f.rate.id
    queries = collect_queries([])
    assert Enum.any?(queries, &String.contains?(String.downcase(&1), "tax_rates"))
    refute Enum.any?(queries, &String.contains?(String.downcase(&1), "shipping_rates"))
    refute Enum.any?(queries, &String.contains?(String.downcase(&1), "shipping_zones"))
  end

  test "checks every marked line against the winning rate at the order timestamp", f do
    at = ~U[2026-01-01 00:00:00.000000Z]

    rate =
      rate!(%{
        code: "POSITIVE",
        country_code: "US",
        product_tax_category: "REDUCED",
        rate_basis_points: 1250,
        starts_at: at,
        ends_at: ~U[2026-01-02 00:00:00.000000Z]
      })

    rate!(%{code: "FALLBACK", country_code: "US", rate_basis_points: 50, precedence_rank: 1})
    second = insert_line!(f.order.id, f.revision, f.occurrence, 2, rate, 13)
    # An unrelated occurrence on this order must not affect this result.
    insert_line!(f.order.id, f.revision, UUIDv7.generate(), 3, rate, 99)

    assert {:ok, %{as_of: ^at, tax_enabled: true, lines: [first, positive]}} =
             evaluate(f.order.id, f.occurrence)

    assert first.line_id == f.line_id
    assert positive.line_id == second
    assert positive.rate_id == rate.id
    assert positive.rate_bps == 1250
    assert positive.tax_minor == 13
    assert positive.source.starts_at == at
    assert positive.source.ends_at == rate.ends_at
    insert_line!(f.order.id, f.revision, f.occurrence, 4, rate, 12)
    assert {:error, :invalid_membership_tax_evidence} = evaluate(f.order.id, f.occurrence)
  end

  test "distinguishes a persisted blank region from nil", f do
    sql!("UPDATE tax_rates SET region_code='' WHERE id=$1", [dump(f.rate.id)])
    assert {:error, %{code: "TAX_RATE_NOT_FOUND"}} = evaluate(f.order.id, f.occurrence)
    sql!("UPDATE orders SET shipping_region_code='' WHERE id=$1", [dump(f.order.id)])
    assert {:ok, %{region: ""}} = evaluate(f.order.id, f.occurrence)
  end

  test "does not re-evaluate a previously accepted occurrence", f do
    # Exercise the accepted read guard with complete, rollback-only fixtures.
    id = dump(UUIDv7.generate())

    assert {:ok, frozen} = freeze(f.order.id, f.occurrence)

    sql!(
      """
      INSERT INTO order_line_component_allocation_sets
        (id,order_id,offer_revision_id,occurrence_key,target_fingerprint,allocation_fingerprint,
         pricing_fingerprint,allocation_rule_version,currency,tax_context)
      VALUES ($1,$2,$3,$4,'target','allocation','pricing','v1','USD',$5::jsonb)
      """,
      [id, dump(f.order.id), dump(f.revision), dump(f.occurrence), frozen]
    )

    assert {:ok, _} = evaluate(f.order.id, f.occurrence)

    sql!(
      """
      INSERT INTO order_line_component_allocations
        (id, allocation_set_id, order_line_item_id, offer_component_id, component_instance_id,
         evaluation_line_id, gross_minor, discount_minor, net_minor, tax_minor)
      SELECT $1, $2, $3, id, $4, $5, 100, 0, 100, 0
      FROM membership_offer_revision_components WHERE revision_id=$6
      """,
      [
        UUIDv7.bingenerate(),
        id,
        dump(f.line_id),
        UUIDv7.bingenerate(),
        UUIDv7.bingenerate(),
        dump(f.revision)
      ]
    )

    sql!("UPDATE order_line_component_allocation_sets SET accepted_at=now() WHERE id=$1", [id])
    sql!("SET CONSTRAINTS ALL IMMEDIATE", [])
    assert {:error, :invalid_membership_tax_evidence} = evaluate(f.order.id, f.occurrence)
  end

  test "rejects a missing marked occurrence and region mismatch", f do
    assert {:error, _} = evaluate(f.order.id, UUIDv7.generate())
    sql!("UPDATE tax_rates SET region_code='CA' WHERE id=$1", [dump(f.rate.id)])
    assert {:error, %{code: "TAX_RATE_NOT_FOUND"}} = evaluate(f.order.id, f.occurrence)
  end

  test "billing-only jurisdiction cannot substitute for shipping evidence", f do
    sql!("UPDATE orders SET shipping_country_code=NULL, billing_country_code='US' WHERE id=$1", [
      dump(f.order.id)
    ])

    assert {:error, _} = evaluate(f.order.id, f.occurrence)
  end

  test "rejects a different winning snapshot and respects the persisted as-of", f do
    rate!(%{
      code: "REG#{System.unique_integer([:positive])}",
      country_code: "US",
      product_tax_category: "STANDARD",
      rate_basis_points: 1500,
      precedence_rank: 1,
      starts_at: ~U[2025-01-01 00:00:00Z]
    })

    assert {:error, :invalid_membership_tax_evidence} =
             evaluate(f.order.id, f.occurrence)

    sql!("UPDATE orders SET tax_as_of='2024-01-01T00:00:00Z' WHERE id=$1", [dump(f.order.id)])
    assert {:ok, _} = evaluate(f.order.id, f.occurrence)
  end

  test "rejects arbitrary inputs and mismatched line money", f do
    assert {:error, _} = MembershipTaxEvaluation.evaluate_for_system(f.order.id, f.occurrence)

    assert {:error, _} =
             evaluate(f.order.id, %{occurrence_key: f.occurrence, tax_enabled?: false})

    assert {:error, _} = evaluate(%{id: f.order.id, tax_rates: [f.rate]}, f.occurrence)

    assert {:error, _} =
             evaluate(f.order.id, Ecto.UUID.generate())

    sql!("UPDATE orders SET currency_code='EUR' WHERE id=$1", [dump(f.order.id)])
    assert {:error, _} = evaluate(f.order.id, f.occurrence)
  end

  test "freezes multiple lines using database timestamp JSON and binary UUID order", f do
    at = ~U[2026-01-01 00:00:00.123456Z]

    sql!("UPDATE orders SET tax_as_of='2026-01-01T00:00:00.123456' WHERE id=$1", [
      dump(f.order.id)
    ])

    rate =
      rate!(%{
        code: "POSITIVE_FREEZE",
        country_code: "US",
        product_tax_category: "REDUCED",
        rate_basis_points: 1250,
        starts_at: at,
        ends_at: ~U[2026-01-02 00:00:00.654321Z]
      })

    second = insert_line!(f.order.id, f.revision, f.occurrence, 2, rate, 13)

    assert {:ok, {:ok, frozen}} =
             Repo.transaction(fn ->
               sql!("SET LOCAL TIME ZONE 'Pacific/Auckland'", [])
               MembershipTaxEvaluation.freeze_for_system(f.order.id, f.occurrence)
             end)

    assert frozen["as_of"] == "2026-01-01T00:00:00.123456"

    assert Enum.map(frozen["lines"], & &1["line_id"]) ==
             Enum.sort_by([f.line_id, second], &dump/1)

    positive = Enum.find(frozen["lines"], &(&1["line_id"] == second))
    assert positive["tax_minor"] == 13
    assert positive["source"]["starts_at"] == frozen["as_of"]
    assert positive["source"]["ends_at"] == "2026-01-02T00:00:00.654321"
    zero = Enum.find(frozen["lines"], &(&1["line_id"] == f.line_id))
    assert zero["tax_minor"] == 0
    assert zero["source"]["starts_at"] == nil
  end

  test "freeze fails when a selected source changes after evaluation reads it", f do
    handler = "membership-tax-change-#{System.unique_integer([:positive])}"
    pid = self()

    :telemetry.attach(
      handler,
      [:store, :repo, :query],
      fn _, _, metadata, _ ->
        if self() == pid and String.contains?(metadata.query, "tax_rates") and
             String.starts_with?(String.trim_leading(metadata.query), "SELECT") do
          :telemetry.detach(handler)

          Repo.query!(
            "UPDATE tax_rates SET shipping_taxable = NOT shipping_taxable WHERE id=$1",
            [dump(f.rate.id)],
            log: false
          )

          send(pid, :source_changed)
        end
      end,
      nil
    )

    on_exit(fn -> :telemetry.detach(handler) end)
    assert {:error, :invalid_membership_tax_evidence} = freeze(f.order.id, f.occurrence)
    assert_received :source_changed
  end

  test "freeze rejects invalid occurrences", f do
    assert {:error, _} = freeze(f.order.id, UUIDv7.generate())
    assert {:error, _} = MembershipTaxEvaluation.freeze_for_system(f.order.id, f.occurrence)
  end

  defp freeze(order, occurrence) do
    {:ok, result} =
      Repo.transaction(fn -> MembershipTaxEvaluation.freeze_for_system(order, occurrence) end)

    result
  end

  defp evaluate(order, occurrence) do
    {:ok, result} =
      Repo.transaction(fn -> MembershipTaxEvaluation.evaluate_for_system(order, occurrence) end)

    result
  end

  defp rate!(attrs),
    do:
      TaxRate
      |> Ash.Changeset.for_create(:create, attrs, context: @system)
      |> Ash.create!(domain: Store.Pricing, authorize?: false, context: @system)

  defp dump(id), do: Ecto.UUID.dump!(id)
  defp sql!(query, params), do: Repo.query!(query, params, log: false)

  defp collect_queries(acc) do
    receive do
      {:query, query} -> collect_queries([query | acc])
    after
      0 -> acc
    end
  end
end
