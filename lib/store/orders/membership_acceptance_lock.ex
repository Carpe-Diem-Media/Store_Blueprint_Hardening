defmodule Store.Orders.MembershipAcceptanceLock do
  @moduledoc """
  Classifies membership occurrences inside the caller's attested, budgeted
  READ COMMITTED transaction. Acquires the complete manifest lock for fresh work.
  """

  alias Store.Orders.{MembershipAcceptanceManifest, MembershipOccurrence}
  alias Store.Orders.MembershipAcceptanceManifest.Proposal
  alias Store.Repo

  def classify_for_system(occurrences, backend) do
    case MembershipOccurrence.resolve_batch_for_system(occurrences) do
      :new -> derive_and_lock(hd(occurrences).order_id, occurrences, backend)
      result -> result
    end
  end

  defp derive_and_lock(order_id, occurrences, backend) do
    proposals =
      Enum.map(occurrences, fn p ->
        struct!(
          Proposal,
          Map.take(p, [:order_id, :occurrence_key, :offer_revision_id, :offer_fingerprint])
        )
      end)

    checked =
      with {:ok, manifest} <- MembershipAcceptanceManifest.derive(order_id, proposals) do
        lock!(manifest, backend)
        MembershipAcceptanceManifest.recheck(manifest)
      end

    # A winner can become visible during derivation or while we wait. Only
    # immutable replay/conflict can supersede a changed manifest, never a write.
    case {MembershipOccurrence.resolve_batch_for_system(occurrences), checked} do
      {:new, :ok} -> :fresh
      {:new, error} -> error
      {classified, _} -> classified
    end
  end

  defp lock!(manifest, backend) do
    case Repo.query(
           "SELECT public.lock_membership_acceptance_manifest($1::uuid, $2::uuid[])",
           [
             Ecto.UUID.dump!(manifest.order_id),
             Enum.map(manifest.revision_ids, &Ecto.UUID.dump!/1)
           ]
         ) do
      {:ok, %{num_rows: 1, connection_id: ^backend}} ->
        :ok

      {:error, %Postgrex.Error{postgres: %{pg_code: "55P03"}, connection_id: ^backend}} ->
        Repo.rollback(:manifest_lock_timeout)

      {:error, error} ->
        raise error

      _ ->
        raise "membership manifest lock returned an unexpected backend or result"
    end
  end
end
