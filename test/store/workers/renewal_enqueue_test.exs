defmodule Store.Workers.RenewalEnqueueTest do
  use Store.DataCase, async: false

  alias Store.Workers.ProcessSubscriptionRenewalWorker, as: Renewal

  test "immediate and scheduled work share the persisted occurrence job" do
    id = Ash.UUIDv7.generate()
    key = "sub:#{id}:end:2026-12-01T00:00:00Z"
    assert {:ok, :inserted} = Renewal.enqueue(id, key, schedule_in: 30)
    assert {:ok, :existing} = Renewal.enqueue(id, key)
    assert {:ok, :existing} = Renewal.enqueue(id, key, schedule_in: 30)
  end

  test "a unique lock conflict without a persisted job cannot confirm a retry" do
    assert {:error, %{code: "INTERNAL_ERROR"}} =
             Renewal.enqueue_result(
               {:ok, %Oban.Job{conflict?: true, state: "available", id: nil}}
             )

    assert {:error, :unavailable} = Renewal.enqueue_result({:error, :unavailable})
  end
end
