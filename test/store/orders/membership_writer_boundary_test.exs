defmodule Store.Orders.MembershipWriterBoundaryTest do
  use ExUnit.Case, async: true

  alias Store.Orders.MembershipWriterBoundary

  test "accepts the writer login only without privileged role membership" do
    assert MembershipWriterBoundary.valid_identity?([
             "model_b_allocation_writer",
             "model_b_allocation_writer",
             "f",
             "f",
             "f",
             "0"
           ])
  end

  test "rejects forged identities, privileged roles and unexpected memberships" do
    for row <- [
          ["other", "model_b_allocation_writer", "f", "f", "f", "0"],
          ["model_b_allocation_writer", "other", "f", "f", "f", "0"],
          ["model_b_allocation_writer", "model_b_allocation_writer", "t", "f", "f", "0"],
          ["model_b_allocation_writer", "model_b_allocation_writer", "f", "t", "f", "0"],
          ["model_b_allocation_writer", "model_b_allocation_writer", "f", "f", "t", "0"],
          ["model_b_allocation_writer", "model_b_allocation_writer", "f", "f", "f", "1"],
          []
        ] do
      refute MembershipWriterBoundary.valid_identity?(row)
    end
  end
end
