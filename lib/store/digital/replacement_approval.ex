defmodule Store.Digital.ReplacementApproval do
  @moduledoc "Compares the resolved download plan with the staff-approved allocation."

  alias Store.Repo
  alias Store.Support.Errors.Error

  def lookup(order_id) do
    case Repo.query!(
           "SELECT digital_approval FROM late_checkout_allocations WHERE replacement_order_id=$1::text::uuid",
           [order_id]
         ).rows do
      [] -> :ordinary
      [[approval]] -> approval
    end
  end

  # New links must acquire FK key-share locks on their product or variant.
  # Lock those targets first, then read existing links and files in a fresh statement.
  def lock_catalog(order_id) do
    true = Repo.in_transaction?()

    %{rows: _} =
      Repo.query!(
        """
        SELECT v.id FROM order_line_items i
        JOIN variants v ON v.id=i.variant_id_snapshot JOIN products p ON p.id=v.product_id
        WHERE i.order_id=$1::text::uuid ORDER BY p.id,v.id FOR UPDATE OF p,v
        """,
        [order_id]
      )

    %{rows: _} =
      Repo.query!(
        """
        SELECT l.id FROM order_line_items i
        JOIN variants v ON v.id=i.variant_id_snapshot
        JOIN product_digital_links l ON l.variant_id=v.id OR l.product_id=v.product_id
        JOIN digital_assets a ON a.id=l.digital_asset_id
        WHERE i.order_id=$1::text::uuid ORDER BY l.id,a.id FOR SHARE OF l,a
        """,
        [order_id]
      )

    :ok
  end

  # Original and replacement line IDs differ. The copy preserves the unique line number.
  def snapshot(lines, plan, defaults) do
    entries = Map.new(plan)

    lines
    |> Enum.sort_by(& &1.line_no)
    |> Enum.map(fn line ->
      %{
        "line" => line.line_no,
        "variant" => line.variant_id_snapshot,
        "title" => line.product_title_snapshot,
        "quantity" => line.quantity,
        "assets" => Enum.map(Map.fetch!(entries, line.id), &evidence(&1, defaults))
      }
    end)
  end

  def check(:ordinary, _, _, _), do: :ok

  def check(%{"lines" => approved}, lines, plan, defaults) do
    if approved == snapshot(lines, plan, defaults), do: :ok, else: paused()
  end

  def check(_, _, _, _), do: paused()

  def paused do
    {:error,
     Error.new("DIGITAL_GRANT_DENIED", "Approved downloads require staff review", %{
       reason: :digital_asset_unavailable
     })}
  end

  # Called under the grant lock. Receipts count authorized links only; the
  # legacy download counter belongs to the worker and is never changed here.
  def record_issuance(%{max_downloads: nil}), do: :ok

  def record_issuance(%{id: id, max_downloads: cap}) do
    result =
      Repo.query!(
        """
        INSERT INTO replacement_download_issuances (grant_id, slot)
        SELECT $1::text::uuid, COALESCE(MAX(slot), 0) + 1
        FROM replacement_download_issuances WHERE grant_id=$1::text::uuid
        HAVING COALESCE(MAX(slot), 0) < $2::bigint
        ON CONFLICT (grant_id, slot) DO NOTHING
        """,
        [id, cap]
      )

    case result.num_rows do
      1 -> :ok
      0 -> {:error, Error.new("DIGITAL_GRANT_DENIED", "Approved download link limit reached")}
    end
  end

  def limits(link, config) do
    ttl =
      positive(link.grant_expires_in_days) ||
        positive(Keyword.get(config, :default_grant_ttl_days, 30))

    count =
      positive(link.grant_max_downloads) || positive(Keyword.get(config, :default_max_downloads))

    {ttl, count}
  end

  defp positive(n) when is_integer(n) and n > 0, do: n
  defp positive(_), do: nil

  defp evidence(%{link: link, asset: asset}, defaults) do
    {ttl, count} = limits(link, defaults)

    locator = [
      asset.storage_provider,
      asset.storage_bucket,
      asset.storage_object_key,
      asset.checksum_sha256
    ]

    %{
      "id" => asset.id,
      "key" => asset.key,
      "title" => asset.title,
      "type" => asset.content_type,
      "bytes" => asset.byte_size,
      "identity" => Base.encode16(:crypto.hash(:sha256, :erlang.term_to_binary(locator))),
      "ttl_days" => ttl,
      "max_downloads" => count
    }
  end
end
