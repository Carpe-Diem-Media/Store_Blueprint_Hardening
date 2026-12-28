defmodule Store.Orders.MembershipAllocationPreparation do
  @moduledoc """
  Read-only preparation for a non-discounted membership occurrence.

  The protected writer owns authentication, budgets and the complete Order
  manifest lock and recheck before staging lines. Only that transaction may
  use a prepared result. Preparation neither accepts an Order nor proves payment.
  An immutable replay needs no pricing reads or write transaction.
  """

  require Ash.Query

  alias Store.Orders.{
    MembershipAllocationFingerprint,
    MembershipComponentTaxAllocation,
    MembershipOccurrence,
    MembershipTaxEvaluation
  }

  alias Store.Pricing.{
    Evaluator,
    MembershipDiscountProvenance,
    MembershipOfferRevision,
    MembershipOfferRevisionComponent
  }

  alias Store.Pricing.Contract.{Input, Line}
  alias Store.Repo

  @invalid {:error, :invalid_membership_allocation}

  @doc "Returns {:prepared, header, rows} for fresh evidence or {:ok, set, rows} for replay."
  def prepare_for_system(proposal) do
    case MembershipOccurrence.resolve_for_system(proposal) do
      :new -> prepare_fresh(proposal)
      result -> result
    end
  end

  defp prepare_fresh(p) do
    with {:ok, tax, order, lines} <-
           MembershipTaxEvaluation.freeze_with_sources_for_system(p.order_id, p.occurrence_key),
         true <- complete_lines?(p, lines),
         :ok <- reconcile_order(order.id),
         {:ok, revision, components} <- accepted_offer_for_system(p, order.currency_code),
         true <- matching_categories?(p.mappings, lines, components),
         {:ok, pricing} <- evaluate(p.mappings, order, lines, revision, components),
         {:ok, rows} <- allocate(p.mappings, lines, pricing.components) do
      prepare_header(p, order.currency_code, pricing.fingerprint, tax, rows)
    else
      {:error, _} = error -> error
      _ -> @invalid
    end
  end

  defp complete_lines?(p, lines) do
    Enum.any?(lines, &(&1.net_line_total_minor > 0)) and
      Enum.all?(lines, &(&1.membership_offer_revision_id_snapshot == p.offer_revision_id)) and
      MapSet.new(lines, & &1.id) == MapSet.new(p.mappings, & &1.order_line_item_id)
  end

  # Aggregate the whole Order without imposing an occurrence limit on the Order.
  # Effective shipping and its own tax never enter the component bases.
  # Checkout authenticates the quote. Only its unique shipping adjustment
  # may remain, and a missing comparison field must not pass via SQL NULL.
  defp reconcile_order(id) do
    sql = """
    /* membership_order_totals */
    SELECT 1 FROM public.orders o
    JOIN LATERAL (
      SELECT sum(line_total_minor) AS subtotal, sum(tax_minor) AS tax,
             bool_and(currency=o.currency_code AND discount_allocated_minor=0
                      AND net_line_total_minor=line_total_minor) AS undiscounted
      FROM public.order_line_items WHERE order_id=o.id
    ) totals ON totals.undiscounted
    WHERE o.id=$1 AND o.items_subtotal_minor=totals.subtotal
      AND o.shipping_total_minor=o.shipping_cost_minor_effective
      AND o.shipping_total_minor>=0 AND o.shipping_tax_minor>=0
      AND o.tax_total_minor=totals.tax+o.shipping_tax_minor
      AND o.grand_total_minor=totals.subtotal+o.shipping_total_minor+o.tax_total_minor
      AND NOT EXISTS (
        SELECT FROM public.order_adjustments a WHERE a.order_id=o.id
          AND (a.kind='shipping' AND a.source_kind='shipping_quote'
               AND a.currency=o.currency_code AND a.currency=o.shipping_quote_currency_code
               AND a.amount_minor=o.shipping_quote_amount_minor
               AND a.amount_minor=o.shipping_cost_minor_original
               AND a.amount_minor=o.shipping_total_minor
               AND a.source_code=o.shipping_method_code AND btrim(a.source_code)<>''
               AND a.source_id IS NOT DISTINCT FROM o.shipping_rule_id
               AND o.shipping_quote_hash ~ '^[0-9a-f]{64}$') IS NOT TRUE
      )
    """

    case Repo.query(sql, [Ecto.UUID.dump!(id)], log: false) do
      {:ok, %{rows: [[1]]}} -> :ok
      {:error, _} = error -> error
      _ -> @invalid
    end
  end

  @doc false
  def accepted_offer_for_system(p, currency) do
    id = p.offer_revision_id

    with {:ok, %{status: "accepted", currency: ^currency} = revision} <-
           Ash.get(MembershipOfferRevision, id, domain: Store.Pricing, authorize?: false),
         true <- not is_nil(revision.accepted_at) and revision.fingerprint == p.offer_fingerprint,
         {:ok, components} <-
           MembershipOfferRevisionComponent
           |> Ash.Query.filter(revision_id == ^id)
           |> Ash.Query.limit(17)
           |> Ash.read(domain: Store.Pricing, authorize?: false) do
      {:ok, revision, components}
    else
      {:error, _} = error -> error
      _ -> @invalid
    end
  end

  defp matching_categories?(mappings, lines, components) do
    categories = Map.new(lines, &{&1.id, &1.tax_category_snapshot})

    treatments =
      Map.new(components, &{&1.id, &1.tax_treatment_key |> String.trim() |> String.upcase()})

    Enum.all?(mappings, fn m ->
      categories[m.order_line_item_id] == treatments[m.offer_component_id]
    end)
  end

  defp evaluate(mappings, order, lines, revision, components) do
    ids = Map.new(mappings, &{&1.order_line_item_id, &1.evaluation_line_id})

    input = %Input{
      as_of: order.tax_as_of,
      currency: order.currency_code,
      lines:
        Enum.map(lines, fn l ->
          %Line{
            id: Map.fetch!(ids, l.id),
            line_no: l.line_no,
            sku_snapshot: l.sku_snapshot,
            product_title_snapshot: l.product_title_snapshot,
            variant_title_snapshot: l.variant_title_snapshot,
            quantity: l.quantity,
            unit_price_minor: l.unit_price_minor,
            line_total_minor: l.line_total_minor
          }
        end)
    }

    mapping =
      Enum.map(
        mappings,
        &%{
          line_id: &1.evaluation_line_id,
          definition_id: &1.offer_component_id,
          instance_id: &1.component_instance_id
        }
      )

    with {:ok, output} <- Evaluator.evaluate(input) do
      MembershipDiscountProvenance.derive(input, output, revision, components, mapping)
    end
  end

  defp allocate(mappings, lines, components) do
    ids = Map.new(mappings, &{&1.order_line_item_id, &1.evaluation_line_id})
    groups = Enum.group_by(components, & &1.line_id)

    Enum.reduce_while(lines, {:ok, []}, fn line, {:ok, rows} ->
      components = Map.fetch!(groups, Map.fetch!(ids, line.id))
      basis = Enum.map(components, &%{instance_id: &1.instance_id, net_minor: &1.gross_minor})

      case MembershipComponentTaxAllocation.allocate(basis, line.tax_minor) do
        {:ok, tax} ->
          allocated = Enum.map(components, &allocation_row(&1, line.id, tax))
          {:cont, {:ok, allocated ++ rows}}

        error ->
          {:halt, error}
      end
    end)
  end

  defp allocation_row(c, line_id, tax) do
    %{
      offer_component_id: c.definition_id,
      component_instance_id: c.instance_id,
      evaluation_line_id: c.line_id,
      order_line_item_id: line_id,
      gross_minor: c.gross_minor,
      discount_minor: c.discount_minor,
      net_minor: c.gross_minor,
      tax_minor: Map.fetch!(tax, c.instance_id)
    }
  end

  defp prepare_header(p, currency, pricing, tax, rows) do
    header = p |> Map.from_struct() |> Map.delete(:mappings) |> Map.put(:currency, currency)
    rows = Enum.sort_by(rows, &Ecto.UUID.dump!(&1.component_instance_id))

    with {:ok, fingerprint} <- MembershipAllocationFingerprint.allocation(header, rows) do
      {:prepared,
       Map.merge(header, %{
         allocation_fingerprint: fingerprint,
         pricing_fingerprint: pricing,
         tax_context: tax
       }), rows}
    end
  end
end
