defmodule Store.MembershipTransactionProof do
  @moduledoc """
  TEST-only routing check shared by the sandbox and the isolated rollback fixture.
  The caller owns the transaction and must authenticate the connection separately.
  """
  alias Store.Orders.{MembershipAcceptanceManifest, MembershipTaxEvaluation}
  alias Store.Repo
  alias Store.Support.ID.UUIDv7

  def budgets! do
    %{command: :set} = Repo.query!("SET LOCAL lock_timeout = '1s'")
    %{command: :set} = Repo.query!("SET LOCAL statement_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL idle_in_transaction_session_timeout = '5s'")
    %{command: :set} = Repo.query!("SET LOCAL transaction_timeout = '10s'")
  end

  def exercise!(proposal, rate_id, rate_code) do
    ref = make_ref()
    :ok = :telemetry.attach(ref, [:store, :repo, :query], &__MODULE__.observe/4, {self(), ref})

    try do
      {backend, _} = identity = transaction_identity()
      order = proposal.order_id
      revision = proposal.offer_revision_id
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

      line = UUIDv7.generate()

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

      {:ok, %{lines: [%{line_id: ^line, rate_id: ^rate_id, tax_minor: 0}]}} =
        MembershipTaxEvaluation.evaluate_for_system(order, proposal.occurrence_key)

      ^identity = transaction_identity()
      verify!(ref, backend, [:insert, :orders, :lines, :headers, :rates])
      {:ok, identity}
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
      cond do
        String.contains?(meta.query, "lock_membership_acceptance_manifest") -> :lock
        String.starts_with?(meta.query, "INSERT INTO public.order_line_items") -> :insert
        String.contains?(meta.query, "order_line_component_allocation_sets") -> :headers
        String.contains?(meta.query, "order_line_items") -> :lines
        String.contains?(meta.query, "membership_offer_revisions") -> :offers
        String.contains?(meta.query, "tax_rates") -> :rates
        String.contains?(meta.query, "orders") -> :orders
        true -> :other
      end

    send(owner, {ref, pid, operation})
  end

  def observe(_, _, _, _), do: :ok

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
