defmodule Store.Orders.MembershipTaxEvaluation do
  @moduledoc """
  Provisional, read-only tax evidence for a constructing membership occurrence.

  Both operations require a constructing transaction. Neither acquires locks
  or establishes acceptance or payment proof.

  `evaluate_for_system/2` retains typed DateTime values and nullable rate windows.
  Use `freeze_for_system/2` under the acceptance locks to obtain a tax_context
  with PostgreSQL's native JSON timestamps for binding as JSONB.
  """

  require Ash.Query
  alias Store.Orders.{Order, OrderLineComponentAllocationSet, OrderLineItem}
  alias Store.Pricing
  alias Store.Pricing.TaxShippingContract.{Input, Line}
  alias Store.Pricing.TaxShippingEvaluator
  alias Store.Repo

  @doc false
  @spec evaluate_for_system(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def evaluate_for_system(order_id, occurrence_key) do
    with {:ok, evaluation, _, _} <- evaluate_sources(order_id, occurrence_key) do
      {:ok, evaluation}
    end
  end

  defp evaluate_sources(order_id, occurrence_key) do
    with true <- uuid_v7?(order_id) and uuid_v7?(occurrence_key),
         true <- Repo.in_transaction?(),
         {:ok, order} <- order_for_system(order_id),
         {:ok, lines} <- read_lines(order_id, occurrence_key),
         true <- valid_lines?(lines, order.currency_code),
         # Read after the marked lines so a concurrent COMMIT cannot slip
         # previously accepted history into a fresh rate evaluation.
         {:ok, false} <- accepted?(order_id, occurrence_key),
         {:ok, taxes, rates} <- select_for_system(order, lines),
         true <- snapshots_match?(lines, taxes),
         {:ok, evaluation} <- evidence(order, occurrence_key, lines, taxes, rates) do
      {:ok, evaluation, order, lines}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_membership_tax_evidence}
    end
  end

  @doc false
  def order_for_system(order_id) do
    with {:ok, %Order{} = order} <-
           Ash.get(Order, order_id, domain: Store.Orders, authorize?: false),
         true <- valid_order?(order) do
      {:ok, order}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_membership_tax_evidence}
    end
  end

  # Use the same enabled-only selection before INSERT and when independently
  # freezing the persisted line snapshots under the acceptance lock.
  @doc false
  def select_for_system(order, lines) do
    with {:ok, rates} <-
           Pricing.tax_rate_candidates_for_system(normalize(order.shipping_country_code)),
         {:ok, output} <- TaxShippingEvaluator.evaluate(input(order, lines, rates)) do
      {:ok, output.line_taxes, rates}
    end
  end

  # The comment is a stable telemetry marker for the single freeze query.
  @freeze_query """
  /* membership_tax_freeze_v1 */
  WITH input AS (SELECT $1::jsonb AS evidence),
  source AS (
    SELECT o.id, o.tax_as_of, i.evidence,
      jsonb_build_object(
        'version', 'membership-tax-v1', 'tax_enabled', true,
        'order_id', o.id, 'occurrence_key', i.evidence->>'occurrence_key',
        'currency', o.currency_code, 'country', upper(btrim(o.shipping_country_code)),
        'region', upper(btrim(o.shipping_region_code)), 'as_of', o.tax_as_of
      ) AS header
    FROM input i JOIN public.orders o ON o.id = (i.evidence->>'order_id')::uuid
  ), entries AS (
    SELECT s.id AS order_id, l.id AS line_id,
      jsonb_build_object(
        'line_id', l.id, 'category', l.tax_category_snapshot,
        'rate_id', l.tax_rate_id_snapshot, 'rate_code', l.tax_rate_code_snapshot,
        'rate_bps', l.tax_rate_bps_snapshot, 'tax_minor', l.tax_minor,
        'net_minor', l.net_line_total_minor,
        'source', jsonb_build_object(
          'id', r.id, 'code', r.code, 'country_code', r.country_code,
          'region_code', r.region_code, 'product_tax_category', r.product_tax_category,
          'rate_basis_points', r.rate_basis_points, 'active', r.active,
          'starts_at', r.starts_at, 'ends_at', r.ends_at,
          'precedence_rank', r.precedence_rank, 'shipping_taxable', r.shipping_taxable)
      ) AS entry, r.starts_at, r.ends_at, supplied.item
    FROM source s
    JOIN public.order_line_items l ON l.order_id = s.id
      AND l.membership_occurrence_key_snapshot = (s.evidence->>'occurrence_key')::uuid
    LEFT JOIN public.tax_rates r ON r.id = l.tax_rate_id_snapshot
    LEFT JOIN LATERAL (
      SELECT item FROM jsonb_array_elements(s.evidence->'lines') item
      WHERE item->>'line_id' = l.id::text
    ) supplied ON true
  )
  SELECT s.header || jsonb_build_object('lines', jsonb_agg(e.entry ORDER BY e.line_id))
  FROM source s JOIN entries e ON e.order_id = s.id
  WHERE (s.evidence - 'lines' - 'as_of') = (s.header - 'as_of')
    AND ((s.evidence->>'as_of')::timestamptz AT TIME ZONE 'UTC') = s.tax_as_of
  GROUP BY s.header, s.evidence
  HAVING count(*) = jsonb_array_length(s.evidence->'lines')
    AND count(DISTINCT e.line_id) = count(*)
    AND bool_and(coalesce(
      e.item IS NOT NULL AND (e.item - 'source') = (e.entry - 'source')
      AND ((e.item->'source') - 'starts_at' - 'ends_at') =
          ((e.entry->'source') - 'starts_at' - 'ends_at')
      AND ((e.item->'source'->>'starts_at')::timestamptz AT TIME ZONE 'UTC') IS NOT DISTINCT FROM e.starts_at
      AND ((e.item->'source'->>'ends_at')::timestamptz AT TIME ZONE 'UTC') IS NOT DISTINCT FROM e.ends_at
    , false))
  """

  @doc """
  Freezes the provisional evaluation against the current database sources.
  Must be called in the constructing transaction with acceptance locks held.
  """
  @spec freeze_for_system(String.t(), String.t()) :: {:ok, map()} | {:error, term()}
  def freeze_for_system(order_id, occurrence_key) do
    with {:ok, frozen, _, _} <- freeze_with_sources_for_system(order_id, occurrence_key) do
      {:ok, frozen}
    end
  end

  # Reuse the exact Order and line snapshots used for rate selection.
  @doc false
  def freeze_with_sources_for_system(order_id, occurrence_key) do
    with {:ok, evidence, order, lines} <- evaluate_sources(order_id, occurrence_key),
         {:ok, %{rows: [[frozen]]}} <- Repo.query(@freeze_query, [evidence], log: false) do
      {:ok, frozen, order, lines}
    else
      {:error, _} = error -> error
      _ -> {:error, :invalid_membership_tax_evidence}
    end
  end

  defp accepted?(order_id, occurrence_key) do
    OrderLineComponentAllocationSet
    |> Ash.Query.filter(
      order_id == ^order_id and occurrence_key == ^occurrence_key and not is_nil(accepted_at)
    )
    |> Ash.exists(domain: Store.Orders, authorize?: false)
  end

  defp read_lines(order_id, occurrence_key) do
    OrderLineItem
    |> Ash.Query.filter(
      order_id == ^order_id and membership_occurrence_key_snapshot == ^occurrence_key
    )
    |> Ash.Query.limit(17)
    |> Ash.read(domain: Store.Orders, authorize?: false)
  end

  defp valid_order?(order) do
    not is_nil(order.totals_finalized_at) and match?(%DateTime{}, order.tax_as_of) and
      present?(order.currency_code) and present?(order.shipping_country_code) and
      (is_nil(order.shipping_region_code) or is_binary(order.shipping_region_code))
  end

  defp valid_lines?(lines, currency) do
    length(lines) in 1..16 and
      Enum.count(Enum.uniq_by(lines, & &1.membership_offer_revision_id_snapshot)) == 1 and
      Enum.all?(lines, &valid_line?(&1, currency))
  end

  defp valid_line?(line, currency) do
    not is_nil(line.membership_offer_revision_id_snapshot) and line.quantity == 1 and
      line.currency == currency and line.line_no > 0 and valid_money?(line) and
      present?(line.tax_category_snapshot) and
      line.tax_category_snapshot == normalize(line.tax_category_snapshot)
  end

  defp valid_money?(line) do
    line.unit_price_minor >= 0 and line.line_total_minor == line.unit_price_minor and
      line.discount_allocated_minor >= 0 and
      line.discount_allocated_minor <= line.line_total_minor and
      line.net_line_total_minor == line.line_total_minor - line.discount_allocated_minor and
      line.tax_minor >= 0
  end

  defp input(order, lines, rates) do
    %Input{
      as_of: order.tax_as_of,
      currency: order.currency_code,
      destination_country_code: normalize(order.shipping_country_code),
      destination_region_code: normalize(order.shipping_region_code),
      subtotal_minor: Enum.sum_by(lines, & &1.net_line_total_minor),
      shipping_weight_grams: 0,
      shipping_rates: [],
      shipping_enabled?: false,
      tax_enabled?: true,
      tax_rates: rates,
      lines:
        Enum.map(lines, fn l ->
          %Line{
            line_id: l.id,
            line_no: l.line_no,
            net_line_total_minor: l.net_line_total_minor,
            tax_category_snapshot: l.tax_category_snapshot
          }
        end)
    }
  end

  defp snapshots_match?(lines, taxes) do
    Enum.all?(lines, fn line ->
      tax = Enum.find(taxes, &(&1.line_id == line.id))

      tax && tax.tax_rate_id == line.tax_rate_id_snapshot &&
        tax.tax_rate_code == line.tax_rate_code_snapshot &&
        tax.tax_rate_bps == line.tax_rate_bps_snapshot && tax.tax_minor == line.tax_minor
    end)
  end

  defp evidence(order, occurrence, lines, taxes, rates) do
    entries =
      Enum.map(taxes, fn tax ->
        line = Enum.find(lines, &(&1.id == tax.line_id))
        rate = Enum.find(rates, &(&1.id == tax.tax_rate_id))

        %{
          line_id: line.id,
          category: line.tax_category_snapshot,
          rate_id: rate.id,
          rate_code: rate.code,
          rate_bps: rate.rate_basis_points,
          tax_minor: line.tax_minor,
          net_minor: line.net_line_total_minor,
          source: %{
            id: rate.id,
            code: rate.code,
            country_code: rate.country_code,
            region_code: rate.region_code,
            product_tax_category: rate.product_tax_category,
            rate_basis_points: rate.rate_basis_points,
            active: rate.active?,
            starts_at: rate.starts_at,
            ends_at: rate.ends_at,
            precedence_rank: rate.precedence_rank,
            shipping_taxable: rate.shipping_taxable
          }
        }
      end)

    {:ok,
     %{
       version: "membership-tax-v1",
       tax_enabled: true,
       order_id: order.id,
       occurrence_key: occurrence,
       currency: order.currency_code,
       country: normalize(order.shipping_country_code),
       region: normalize(order.shipping_region_code),
       as_of: order.tax_as_of,
       lines: entries
     }}
  end

  defp present?(s), do: is_binary(s) and String.trim(s) != ""

  defp uuid_v7?(value) when is_binary(value) do
    case Ecto.UUID.dump(value) do
      {:ok, <<_::48, 7::4, _::12, 2::2, _::62>> = raw} -> Ecto.UUID.load!(raw) == value
      _ -> false
    end
  end

  defp uuid_v7?(_), do: false
  defp normalize(nil), do: nil
  defp normalize(s), do: s |> String.trim() |> String.upcase()
end
