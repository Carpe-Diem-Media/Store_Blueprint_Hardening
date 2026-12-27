defmodule Store.Orders.MembershipComponentTaxAllocationTest do
  use ExUnit.Case, async: true

  alias Store.Orders.MembershipComponentTaxAllocation

  @a "018f0000-0000-7000-8000-000000000001"
  @b "018f0000-0000-7000-8000-000000000002"
  @zero "018f0000-0000-7000-8000-000000000003"

  test "attributes accepted line tax using integer floor and binary instance UUID remainder" do
    rows = [%{instance_id: @b, net_minor: 50}, %{instance_id: @a, net_minor: 50}]
    assert {:ok, amounts} = MembershipComponentTaxAllocation.allocate(rows, 1)
    assert amounts == %{@a => 1, @b => 0}
    assert {:ok, ^amounts} = MembershipComponentTaxAllocation.allocate(Enum.reverse(rows), 1)
  end

  test "zero-net components never receive a tax remainder" do
    rows = [%{instance_id: @zero, net_minor: 0}, %{instance_id: @a, net_minor: 2}]
    assert {:ok, %{@a => 1, @zero => 0}} = MembershipComponentTaxAllocation.allocate(rows, 1)
  end

  test "rejects positive tax with zero total net and duplicate instance IDs" do
    assert {:error, :invalid_tax_allocation} =
             MembershipComponentTaxAllocation.allocate([%{instance_id: @a, net_minor: 0}], 1)

    assert {:error, :invalid_tax_allocation} =
             MembershipComponentTaxAllocation.allocate(
               [%{instance_id: @a, net_minor: 1}, %{instance_id: @a, net_minor: 1}],
               1
             )
  end

  test "accepts zero tax for a zero-net line" do
    assert {:ok, %{@a => 0}} =
             MembershipComponentTaxAllocation.allocate([%{instance_id: @a, net_minor: 0}], 0)
  end

  test "unequal bases receive floors and multiple remainder units in UUID order" do
    zero = "018f0000-0000-7000-8000-000000000000"
    c = "018f0000-0000-7000-8000-000000000004"

    rows = [
      %{instance_id: c, net_minor: 1},
      %{instance_id: @b, net_minor: 2},
      %{instance_id: zero, net_minor: 0},
      %{instance_id: @a, net_minor: 3}
    ]

    # The last UUID has the largest fractional share but gets no remainder.
    expected = %{zero => 0, @a => 3, @b => 2, c => 0}
    assert {:ok, ^expected} = MembershipComponentTaxAllocation.allocate(rows, 5)
    assert {:ok, ^expected} = MembershipComponentTaxAllocation.allocate(Enum.reverse(rows), 5)
  end

  test "accepts up to sixteen unique components and conserves large integers" do
    rows =
      for n <- 1..16 do
        id =
          "018f0000-0000-7000-8000-" <>
            (n |> Integer.to_string(16) |> String.downcase() |> String.pad_leading(12, "0"))

        %{instance_id: id, net_minor: n * 1_000_000_000_000_000_000}
      end

    tax = 9_999_999_999_999_999_999_999_999
    assert {:ok, amounts} = MembershipComponentTaxAllocation.allocate(rows, tax)
    assert map_size(amounts) == 16
    assert Enum.sum(Map.values(amounts)) == tax
    assert {:error, :invalid_tax_allocation} = MembershipComponentTaxAllocation.allocate([], tax)

    extra = %{instance_id: "018f0000-0000-7000-8000-000000000011", net_minor: 1}

    assert {:error, :invalid_tax_allocation} =
             MembershipComponentTaxAllocation.allocate([extra | rows], tax)
  end

  test "rejects malformed inputs, noncanonical or invalid UUIDs, and invalid amounts" do
    valid = %{instance_id: @a, net_minor: 1}

    invalid_rows = [
      :invalid,
      %{},
      %{instance_id: @a},
      %{instance_id: @a, net_minor: -1},
      %{instance_id: @a, net_minor: 1.0},
      %{instance_id: "invalid", net_minor: 1},
      %{instance_id: String.upcase(@a), net_minor: 1},
      %{instance_id: "018f0000-0000-4000-8000-000000000001", net_minor: 1},
      %{instance_id: "018f0000-0000-7000-0000-000000000001", net_minor: 1}
    ]

    for row <- invalid_rows do
      assert {:error, :invalid_tax_allocation} =
               MembershipComponentTaxAllocation.allocate([row], 1)
    end

    for tax <- [-1, 1.0, nil] do
      assert {:error, :invalid_tax_allocation} =
               MembershipComponentTaxAllocation.allocate([valid], tax)
    end

    assert {:error, :invalid_tax_allocation} =
             MembershipComponentTaxAllocation.allocate(:invalid, 0)
  end
end
