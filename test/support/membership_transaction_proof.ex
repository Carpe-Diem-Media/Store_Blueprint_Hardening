defmodule Store.MembershipTransactionProof do
  @moduledoc """
  TEST-only routing check shared by the sandbox and the isolated writer fixtures.
  The caller owns the transaction and must authenticate the connection separately.
  """
  alias Store.Orders.{
    MembershipAcceptanceManifest,
    MembershipAllocationPreparation,
    MembershipOccurrence,
    MembershipTaxEvaluation
  }

  alias Store.Repo
  alias Store.Support.ID.UUIDv7

  def budgets! do
    %{command: :set} = Repo.query!("SET LOCAL lock_timeout = '1s'")
    %{command: :set} = Repo.query!("SET LOCAL statement_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL idle_in_transaction_session_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL transaction_timeout = '10s'")
  end

  def exercise!(proposal, rate_id, rate_code) do
    {:ok, identity, _context} = stage!(proposal, rate_id, rate_code, UUIDv7.generate(), nil)
    {:ok, identity}
  end

  def stage!(proposal, rate_id, rate_code, line, occurrence) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:store, :repo, :query], &__MODULE__.observe/4, {self(), ref})

    try do
      {backend, _} = identity = transaction_identity()
      order = proposal.order_id
      revision = proposal.offer_revision_id

      if occurrence do
        :new = MembershipOccurrence.resolve_for_system(occurrence)
        verify!(ref, backend, [:replay])
      end

      {:ok, manifest} = MembershipAcceptanceManifest.derive(order, [proposal])
      [^revision] = manifest.revision_ids
      verify!(ref, backend, [:orders, :lines, :headers, :offers])

      case Repo.query(
             "SELECT public.lock_membership_acceptance_manifest($1::uuid, $2::uuid[])",
             [Ecto.UUID.dump!(order), Enum.map(manifest.revision_ids, &Ecto.UUID.dump!/1)]
           ) do
        {:ok, %{num_rows: 1, connection_id: ^backend}} ->
          :ok

        {:error, %Postgrex.Error{postgres: %{pg_code: "55P03"}, connection_id: ^backend}} ->
          Repo.rollback(:manifest_lock_timeout)

        {:error, error} ->
          raise error
      end

      verify!(ref, backend, [:lock])
      :ok = MembershipAcceptanceManifest.recheck(manifest)
      verify!(ref, backend, [:orders, :lines, :headers, :offers])

      %{num_rows: 1} =
        Repo.query!(
          """
          INSERT INTO public.order_line_items
            (id, order_id, line_no, currency, quantity, unit_price_minor, line_total_minor,
             sku_snapshot, product_title_snapshot, discount_allocated_minor, net_line_total_minor,
             tax_category_snapshot, tax_rate_id_snapshot, tax_rate_code_snapshot, tax_rate_bps_snapshot,
             tax_minor, membership_offer_revision_id_snapshot, membership_occurrence_key_snapshot,
             inserted_at, updated_at)
          VALUES ($1,$2,1,'USD',1,100,100,'SKU','Membership',0,100,'STANDARD',$3,$4,0,0,$5,$6,now(),now())
          """,
          [
            Ecto.UUID.dump!(line),
            Ecto.UUID.dump!(order),
            Ecto.UUID.dump!(rate_id),
            rate_code,
            Ecto.UUID.dump!(revision),
            Ecto.UUID.dump!(proposal.occurrence_key)
          ]
        )

      {context, result, reads} = prepare!(occurrence, order, proposal.occurrence_key)
      %{"lines" => [%{"line_id" => ^line, "rate_id" => ^rate_id, "tax_minor" => 0}]} = context

      # Round-trip the actual bind value without creating an allocation header.
      %{rows: [[true]]} =
        Repo.query!(
          """
          /* membership_tax_roundtrip */
          SELECT $1::jsonb->'as_of' = to_jsonb(o.tax_as_of)
            AND $1::jsonb#>'{lines,0,source}' = (to_jsonb(r) - 'inserted_at' - 'updated_at')
          FROM public.orders o JOIN public.order_line_items l ON l.order_id=o.id
          JOIN public.tax_rates r ON r.id=l.tax_rate_id_snapshot
          WHERE o.id=$2 AND l.id=$3
          """,
          [context, Ecto.UUID.dump!(order), Ecto.UUID.dump!(line)]
        )

      ^identity = transaction_identity()
      verify!(ref, backend, [:insert] ++ reads ++ [:roundtrip])
      {:ok, identity, result}
    after
      :telemetry.detach(ref)
    end
  end

  defp prepare!(nil, order, occurrence) do
    {:ok, context} = MembershipTaxEvaluation.freeze_for_system(order, occurrence)
    {context, context, [:orders, :lines, :headers, :rates, :freeze]}
  end

  defp prepare!(
         %MembershipOccurrence{order_id: order, occurrence_key: key} = occurrence,
         order,
         key
       ) do
    {:prepared, header, [row]} = MembershipAllocationPreparation.prepare_for_system(occurrence)

    {header.tax_context, {header, row},
     [:replay, :orders, :lines, :headers, :rates, :freeze, :totals, :offers, :components]}
  end

  def replay!(backend, occurrence) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:store, :repo, :query], &__MODULE__.observe/4, {self(), ref})

    try do
      result = MembershipAllocationPreparation.prepare_for_system(occurrence)
      verify!(ref, backend, [:replay])
      result
    after
      :telemetry.detach(ref)
    end
  end

  defp transaction_identity do
    %{rows: [[pid, xid]]} = Repo.query!("SELECT pg_backend_pid(), pg_current_xact_id()::text")
    {pid, xid}
  end

  # Retain only the backend and a fixed operation label, never SQL parameters or rows.
  @doc false
  def observe(_, _, %{result: {:ok, %Postgrex.Result{connection_id: pid}}} = meta, {owner, ref})
      when owner == self() do
    send(owner, {ref, pid, operation(meta.query)})
  end

  def observe(_, _, _, _), do: :ok

  defp operation("/* membership_occurrence_replay */" <> _), do: :replay
  defp operation("/* membership_order_totals */" <> _), do: :totals
  defp operation("/* membership_tax_freeze_v1 */" <> _), do: :freeze
  defp operation("/* membership_tax_roundtrip */" <> _), do: :roundtrip
  defp operation("INSERT INTO public.order_line_items" <> _), do: :insert

  defp operation(query) do
    cond do
      String.contains?(query, "lock_membership_acceptance_manifest") -> :lock
      String.contains?(query, "order_line_component_allocation_sets") -> :headers
      String.contains?(query, "order_line_items") -> :lines
      String.contains?(query, "membership_offer_revision_components") -> :components
      String.contains?(query, "membership_offer_revisions") -> :offers
      String.contains?(query, "tax_rates") -> :rates
      String.contains?(query, "orders") -> :orders
      true -> :other
    end
  end

  defp verify!(ref, backend, expected) do
    receive do
      {^ref, ^backend, :other} ->
        verify!(ref, backend, expected)

      {^ref, ^backend, operation} ->
        [^operation | remaining] = expected
        verify!(ref, backend, remaining)

      {^ref, _, _} ->
        raise "backend changed"
    after
      0 -> [] = expected
    end

    :ok
  end
end
