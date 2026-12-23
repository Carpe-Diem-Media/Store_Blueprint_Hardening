defmodule Store.TestSupport.PhysicalRenewalFixtures do
  @moduledoc false
  import ExUnit.Assertions
  alias Store.Catalog.Variant
  alias Store.Orders.Order
  alias Store.Pricing.TaxRate
  alias Store.Shipping.Facade, as: ShippingFacade
  alias Store.Shipping.Inputs.QuoteRequest
  alias Store.Shipping.{ShippingMethod, ShippingRateRule, ShippingZone}

  def configure_shipping!(%Order{} = order, %Variant{} = variant, currency) do
    zone = create_shipping_zone!("US", "CA")
    method = create_shipping_method!("GROUND-#{System.unique_integer([:positive])}")
    %TaxRate{} = create_tax_rate!("US", "CA")
    rule = create_shipping_rule!(zone.id, method.id, 400, currency)

    postal_code =
      "94105-#{System.unique_integer([:positive]) |> rem(10_000) |> Integer.to_string() |> String.pad_leading(4, "0")}"

    {:ok, request} =
      QuoteRequest.new(%{
        destination_country_code: "US",
        destination_region_code: "CA",
        destination_postal_code: postal_code,
        currency_code: currency,
        shipping_weight_grams: variant.weight_grams
      })

    {:ok, options} = ShippingFacade.quote_options_for_system(request)
    option = Enum.find(options, &(&1.shipping_method_code == method.code))
    assert option

    %Order{} =
      order
      |> Ash.Changeset.for_update(
        :set_shipping_address,
        %{
          shipping_country_code: "US",
          shipping_region_code: "CA",
          shipping_postal_code: postal_code,
          shipping_address_line1: "1 Market St"
        },
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})
      |> Ash.Changeset.for_update(
        :set_shipping_method,
        %{shipping_rate_code: method.code},
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})
      |> Ash.Changeset.for_update(
        :set_shipping_quote_evidence,
        %{
          shipping_quote_hash: "renewal-baseline-#{System.unique_integer([:positive])}",
          shipping_quote_currency_code: option.currency_code,
          shipping_quote_amount_minor: 400,
          shipping_weight_grams: option.shipping_weight_grams,
          shipping_method_code: method.code,
          shipping_zone_id: option.zone_id
        },
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})

    rule
  end

  defp create_shipping_zone!(country_code, region_code) do
    ShippingZone
    |> Ash.Changeset.for_create(
      :create,
      %{
        code: "RENEWAL-ZONE-#{System.unique_integer([:positive])}",
        country_code: country_code,
        region_code: region_code,
        active: true
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})
  end

  defp create_shipping_method!(code) do
    ShippingMethod
    |> Ash.Changeset.for_create(
      :create,
      %{code: code, name: code, active: true, sort_order: 100},
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})
  end

  defp create_shipping_rule!(zone_id, method_id, shipping_cost_minor, currency) do
    ShippingRateRule
    |> Ash.Changeset.for_create(
      :create,
      %{
        code: "RENEWAL-RULE-#{System.unique_integer([:positive])}",
        shipping_zone_id: zone_id,
        shipping_method_id: method_id,
        currency: currency,
        shipping_cost_minor: shipping_cost_minor,
        active: true,
        precedence_rank: 10
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Shipping, authorize?: false, context: %{system?: true})
  end

  defp create_tax_rate!(country_code, region_code) do
    TaxRate
    |> Ash.Changeset.for_create(
      :create,
      %{
        code: "RENEWAL-TAX-#{System.unique_integer([:positive])}",
        country_code: country_code,
        region_code: region_code,
        product_tax_category: "STANDARD",
        rate_basis_points: 0,
        shipping_taxable: true,
        active: true,
        precedence_rank: 10
      },
      context: %{system?: true}
    )
    |> Ash.create!(domain: Store.Pricing, authorize?: false, context: %{system?: true})
  end
end
