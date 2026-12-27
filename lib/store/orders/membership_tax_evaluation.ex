defmodule Store.Orders.MembershipTaxEvaluation do
  @moduledoc """
  Provisional, read-only tax evidence for a constructing membership occurrence.

  The caller must run this inside the constructing transaction. This function
  neither acquires acceptance locks nor establishes acceptance or payment proof.

  The membership-tax-v1 fields as_of, starts_at and ends_at retain their
  DateTime values (or nil for an open rate window). Do not encode this map
  directly as accepted tax_context. The future acceptance transaction must
  freeze timestamps in PostgreSQL's JSON representation.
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
    with true <- uuid_v7?(order_id) and uuid_v7?(occurrence_key),
         true <- Repo.in_transaction?(),
         {:ok, %Order{} = order} <-
           Ash.get(Order, order_id, domain: Store.Orders, authorize?: false),
         true <- valid_order?(order),
         {:ok, lines} <- read_lines(order_id, occurrence_key),
         true <- valid_lines?(lines, order.currency_code),
         # Read after the marked lines so a concurrent COMMIT cannot slip
         # previously accepted history into a fresh rate evaluation.
         {:ok, false} <- accepted?(order_id, occurrence_key),
         {:ok, rates} <-
           Pricing.tax_rate_candidates_for_system(normalize(order.shipping_country_code)),
         input <- input(order, lines, rates),
         {:ok, output} <- TaxShippingEvaluator.evaluate(input),
         true <- snapshots_match?(lines, output.line_taxes) do
      evidence(order, occurrence_key, lines, output.line_taxes, rates)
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
