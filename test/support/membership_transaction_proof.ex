defmodule Store.Orders.MembershipLineSource do
  @moduledoc "Fixed synthetic marked lines for the installed DEV/TEST writer."
  alias Store.Repo

  @type t :: {String.t(), :fixed | String.t()}

  def stage!(backend, occurrences, {rate_id, rate_code}) do
    rate = resolve_rate!(backend, rate_id, rate_code)

    Enum.with_index(occurrences, 1)
    |> Enum.each(fn {p, number} ->
      [line] = Enum.uniq_by(p.mappings, & &1.order_line_item_id)
      insert_line!(backend, p, line.order_line_item_id, number, rate_id, rate)
    end)
  end

  defp resolve_rate!(backend, rate_id, :fixed) do
    %{connection_id: ^backend, rows: [[code, bps]]} =
      Repo.query!(
        "SELECT code, rate_basis_points FROM public.tax_rates WHERE id = $1",
        [Ecto.UUID.dump!(rate_id)]
      )

    case {code, bps} do
      {"JC274ZERO", 0} -> {code, bps, 0}
      {"JC274POS", 750} -> {code, bps, 8}
    end
  end

  defp resolve_rate!(_backend, _rate_id, code) when is_binary(code), do: {code, 0, 0}

  def insert_line!(backend, proposal, line, number, rate_id, rate_code)
      when is_binary(rate_code),
      do: insert_line!(backend, proposal, line, number, rate_id, {rate_code, 0, 0})

  def insert_line!(backend, proposal, line, number, rate_id, {rate_code, bps, tax}) do
    order = proposal.order_id
    revision = proposal.offer_revision_id

    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_items
          (id, order_id, line_no, currency, quantity, unit_price_minor, line_total_minor,
           sku_snapshot, product_title_snapshot, discount_allocated_minor, net_line_total_minor,
           tax_category_snapshot, tax_rate_id_snapshot, tax_rate_code_snapshot, tax_rate_bps_snapshot,
           tax_minor, membership_offer_revision_id_snapshot, membership_occurrence_key_snapshot,
           inserted_at, updated_at)
        VALUES ($1,$2,$7,'USD',1,100,100,'SKU','Membership',0,100,'STANDARD',$3,$4,$8,$9,$5,$6,now(),now())
        """,
        [
          Ecto.UUID.dump!(line),
          Ecto.UUID.dump!(order),
          Ecto.UUID.dump!(rate_id),
          rate_code,
          Ecto.UUID.dump!(revision),
          Ecto.UUID.dump!(proposal.occurrence_key),
          number,
          bps,
          tax
        ]
      )

    :ok
  end
end

defmodule Store.MembershipTransactionProof do
  @moduledoc """
  TEST-only routing check shared by the sandbox and the isolated writer fixtures.
  The caller owns the transaction and must authenticate the connection separately.
  """
  alias Store.Orders.{
    MembershipAcceptanceManifest,
    MembershipAllocationWriter,
    MembershipLineSource,
    MembershipTaxEvaluation
  }

  alias Store.Repo
  alias Store.Support.ID.UUIDv7

  # The private script is loaded explicitly in the isolated VM and TEST.
  defp writer! do
    {:module, writer} = Code.ensure_loaded(MembershipAllocationWriter)
    writer
  end

  def budgets! do
    %{command: :set} = Repo.query!("SET LOCAL lock_timeout = '1s'")
    %{command: :set} = Repo.query!("SET LOCAL statement_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL idle_in_transaction_session_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL transaction_timeout = '10s'")
  end

  def exercise!(proposal, rate_id, rate_code) do
    observe_queries(fn ref ->
      {backend, _} = identity = transaction_identity()
      order = proposal.order_id
      revision = proposal.offer_revision_id
      line = UUIDv7.generate()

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

      MembershipLineSource.insert_line!(backend, proposal, line, 1, rate_id, rate_code)
      {:ok, context} = MembershipTaxEvaluation.freeze_for_system(order, proposal.occurrence_key)
      roundtrip!(context, order, line, rate_id, 0, 0)
      ^identity = transaction_identity()
      verify!(ref, backend, [:insert, :orders, :lines, :headers, :rates, :freeze, :roundtrip])
      {:ok, identity}
    end)
  end

  def accept_batch!(backend, entries, rate_id, rate_code) do
    {^backend, _} = identity = transaction_identity()

    result =
      observe_queries(fn ref ->
        result = run_writer!(ref, backend, entries, {rate_id, rate_code})

        case result do
          {:staged, prepared} ->
            verify_batch!(ref, backend, prepared, rate_id, rate_code, :staged)

          {:replay, _} when rate_code == :fixed ->
            verify!(ref, backend, [:replay], :strict)

          {:replay, _} ->
            verify_read_only!(ref, backend)
        end

        result
      end)

    ^identity = transaction_identity()
    result
  end

  defp run_writer!(ref, backend, entries, source) do
    writer!().accept!(backend, entries, source)
  catch
    # Observe the losing transaction without consuming its rollback.
    :throw, {DBConnection, _, :conflict} = rollback ->
      verify_read_only!(ref, backend)
      throw(rollback)
  end

  # Only the deferred control and isolated TEST checks stop before persistence.
  def stage_batch!(occurrences, rate_id, rate_code) do
    {backend, _} = identity = transaction_identity()

    result =
      observe_queries(fn ref ->
        {:prepared, prepared} =
          writer!().prepare_batch!(backend, occurrences, {rate_id, rate_code})

        verify_batch!(ref, backend, prepared, rate_id, rate_code, :prepared)
        {:prepared, prepared}
      end)

    ^identity = transaction_identity()
    result
  end

  defp verify_batch!(ref, backend, prepared, rate_id, rate_code, phase) do
    reads = [:orders, :lines, :headers, :offers]
    manifest = [:replay] ++ reads ++ [:lock] ++ reads ++ [:replay]
    rate = if rate_code == :fixed, do: [:rates], else: []
    lines = List.duplicate(:insert, length(prepared))

    preparation = [
      :replay,
      :orders,
      :lines,
      :headers,
      :rates,
      :freeze,
      :totals,
      :offers,
      :components
    ]

    queries = Enum.flat_map(prepared, fn _ -> preparation end)

    writes =
      if phase == :staged do
        inserts = Enum.sum_by(prepared, fn {_, rows} -> 1 + length(rows) end)
        List.duplicate(:insert, inserts) ++ [:update]
      else
        []
      end

    verify!(ref, backend, manifest ++ rate ++ lines ++ queries ++ writes)

    Enum.each(prepared, fn {header, [row | _]} ->
      %{"lines" => [%{"rate_bps" => bps, "tax_minor" => tax}]} = header.tax_context
      true = {bps, tax} == {0, 0} or (rate_code == :fixed and {bps, tax} == {750, 8})
      roundtrip!(header.tax_context, header.order_id, row.order_line_item_id, rate_id, bps, tax)
      verify!(ref, backend, [:roundtrip])
    end)
  end

  defp verify_read_only!(ref, backend) do
    receive do
      {^ref, ^backend, op}
      when op in [:other, :replay, :orders, :lines, :headers, :offers, :lock] ->
        verify_read_only!(ref, backend)

      {^ref, _, _} ->
        raise "unexpected operation or backend while resolving membership evidence"
    after
      0 -> :ok
    end
  end

  defp roundtrip!(context, order, line, rate_id, bps, tax) do
    %{
      "lines" => [
        %{"line_id" => ^line, "rate_id" => ^rate_id, "rate_bps" => ^bps, "tax_minor" => ^tax}
      ]
    } = context

    # Compare the actual JSONB bind value with the transaction sources.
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

    :ok
  end

  def replay!(backend, occurrence) do
    observe_queries(fn ref ->
      result = writer!().lookup!([occurrence])
      verify!(ref, backend, [:replay])
      result
    end)
  end

  defp observe_queries(fun) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:store, :repo, :query], &__MODULE__.observe/4, {self(), ref})

    try do
      fun.(ref)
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
    operation =
      case meta.result do
        {:ok, %{command: command}} when command in [:insert, :update, :delete] -> command
        _ -> operation(meta.query)
      end

    send(owner, {ref, pid, operation})
  end

  def observe(_, _, _, _), do: :ok

  defp operation("/* membership_occurrence_replay */" <> _), do: :replay
  defp operation("/* membership_order_totals */" <> _), do: :totals
  defp operation("/* membership_tax_freeze_v1 */" <> _), do: :freeze
  defp operation("/* membership_tax_roundtrip */" <> _), do: :roundtrip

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

  defp verify!(ref, backend, expected, mode \\ :normal) do
    receive do
      {^ref, ^backend, :other} when mode == :normal ->
        verify!(ref, backend, expected)

      {^ref, ^backend, operation} ->
        [^operation | remaining] = expected
        verify!(ref, backend, remaining, mode)

      {^ref, _, _} ->
        raise "backend changed"
    after
      0 -> [] = expected
    end

    :ok
  end
end
