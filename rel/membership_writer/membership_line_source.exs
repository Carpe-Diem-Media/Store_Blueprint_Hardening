defmodule Store.Orders.MembershipLineSource do
  @moduledoc """
  Stage full-charge lines only after the writer has locked and rechecked
  the complete Order. The caller owns the transaction and its rollback.
  """
  alias Store.Orders.{
    MembershipAllocationPreparation,
    MembershipLinePresentation,
    MembershipTaxEvaluation
  }

  alias Store.Repo

  @type t :: [MembershipLinePresentation.t()]

  def stage!(backend, [first | _] = occurrences, presentations) do
    index = index!(presentations)
    {:ok, order} = require_source(MembershipTaxEvaluation.order_for_system(first.order_id))

    lines =
      occurrences
      |> Enum.flat_map(&lines!(&1, order, index))
      |> Enum.sort_by(& &1.line_no)

    # One mapped line cannot belong to two occurrences. Exact coverage also
    # excludes a supplied presentation that no occurrence consumed.
    unless length(lines) == map_size(index) and
             MapSet.size(MapSet.new(lines, & &1.id)) == length(lines),
           do: invalid!()

    {:ok, taxes, _} = require_source(MembershipTaxEvaluation.select_for_system(order, lines))
    by_line = Map.new(taxes, &{&1.line_id, &1})
    Enum.each(lines, &insert!(backend, order, &1, Map.fetch!(by_line, &1.id)))
  end

  defp index!(lines) when is_list(lines) do
    unless Enum.all?(lines, &MembershipLinePresentation.valid?/1) and
             length(Enum.uniq_by(lines, & &1.line_no)) == length(lines),
           do: invalid!()

    index = Map.new(lines, &{&1.order_line_item_id, &1})
    if map_size(index) != length(lines), do: invalid!()
    index
  end

  defp index!(_), do: invalid!()

  defp lines!(p, order, index) do
    {:ok, _, components} =
      require_source(
        MembershipAllocationPreparation.accepted_offer_for_system(p, order.currency_code)
      )

    by_id = Map.new(components, &{&1.id, &1})
    # Classification already validates unique offer component IDs per occurrence.
    unless map_size(by_id) == length(p.mappings) and
             Enum.all?(p.mappings, &Map.has_key?(by_id, &1.offer_component_id)),
           do: invalid!()

    p.mappings
    |> Enum.group_by(& &1.order_line_item_id, &Map.fetch!(by_id, &1.offer_component_id))
    |> Enum.map(fn {id, group} ->
      presentation = Map.get(index, id) || invalid!()
      categories = Enum.map(group, &(&1.tax_treatment_key |> String.trim() |> String.upcase()))
      category = unique_category!(categories)

      %{
        id: id,
        line_no: presentation.line_no,
        sku: presentation.sku_snapshot,
        title: presentation.product_title_snapshot,
        net_line_total_minor: Enum.sum_by(group, & &1.gross_minor),
        tax_category_snapshot: category,
        revision: p.offer_revision_id,
        occurrence: p.occurrence_key
      }
    end)
  end

  defp unique_category!(categories) do
    case Enum.uniq(categories) do
      [category] when category != "" -> category
      _ -> invalid!()
    end
  end

  defp insert!(backend, order, line, tax) do
    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_items
          (id, order_id, line_no, currency, quantity, unit_price_minor, line_total_minor,
           sku_snapshot, product_title_snapshot, discount_allocated_minor, net_line_total_minor,
           tax_category_snapshot, tax_rate_id_snapshot, tax_rate_code_snapshot, tax_rate_bps_snapshot,
           tax_minor, membership_offer_revision_id_snapshot, membership_occurrence_key_snapshot,
           inserted_at, updated_at)
        VALUES ($1,$2,$3,$4,1,$5,$5,$6,$7,0,$5,$8,$9,$10,$11,$12,$13,$14,now(),now())
        """,
        [
          Ecto.UUID.dump!(line.id),
          Ecto.UUID.dump!(order.id),
          line.line_no,
          order.currency_code,
          line.net_line_total_minor,
          line.sku,
          line.title,
          line.tax_category_snapshot,
          Ecto.UUID.dump!(tax.tax_rate_id),
          tax.tax_rate_code,
          tax.tax_rate_bps,
          tax.tax_minor,
          Ecto.UUID.dump!(line.revision),
          Ecto.UUID.dump!(line.occurrence)
        ]
      )

    :ok
  end

  defp require_source({:error, reason}), do: Repo.rollback(reason)
  defp require_source(result), do: result
  defp invalid!, do: Repo.rollback(:invalid_membership_allocation)
end
