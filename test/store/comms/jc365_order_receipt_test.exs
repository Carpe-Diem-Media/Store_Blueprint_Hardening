defmodule Store.Comms.JC365OrderReceiptTest do
  use Store.DataCase, async: false

  alias Store.Comms.EmailOutbox
  alias Store.Orders.Order
  alias Store.TestFixtures
  alias Store.Workers.DeliverEmailOutboxWorker

  test "transactional receipt persists one outbox and a job on the caller's repo" do
    order = order!()

    assert {:ok, {first, second}} =
             Repo.transaction(fn ->
               assert {:ok, first, _notifications} =
                        Store.Comms.enqueue_order_receipt_for_system(order.id,
                          transactional?: true
                        )

               assert {:ok, second, _notifications} =
                        Store.Comms.enqueue_order_receipt_for_system(order.id,
                          transactional?: true
                        )

               {first, second}
             end)

    assert first.id == second.id

    assert Repo.aggregate(
             from(o in "email_outboxes", where: o.order_id == type(^order.id, Ecto.UUID)),
             :count
           ) == 1

    assert length(jobs(first.id)) == 1
  end

  test "transactional receipt creates a job for a pre-existing outbox" do
    order = order!()

    attrs = %{
      order_id: order.id,
      template_kind: :order_receipt,
      to_email: "existing@example.com",
      subject: "receipt",
      idempotency_key: "order_receipt:order:#{order.id}",
      provider: :swoosh
    }

    outbox =
      EmailOutbox
      |> Ash.Changeset.for_create(:enqueue, attrs, context: %{system?: true})
      |> Ash.create!(domain: Store.Comms, authorize?: false, context: %{system?: true})

    assert jobs(outbox.id) == []

    assert {:ok, returned} =
             Repo.transaction(fn ->
               assert {:ok, result, _notifications} =
                        Store.Comms.enqueue_order_receipt_for_system(order.id,
                          transactional?: true
                        )

               result
             end)

    assert returned.id == outbox.id
    assert length(jobs(outbox.id)) == 1
  end

  test "rolling back the caller transaction removes the outbox and job" do
    order = order!()

    assert {:error, {:rollback, outbox_id}} =
             Repo.transaction(
               fn ->
                 assert {:ok, outbox, _notifications} =
                          Store.Comms.enqueue_order_receipt_for_system(order.id,
                            transactional?: true
                          )

                 assert length(jobs(outbox.id)) == 1
                 Repo.rollback({:rollback, outbox.id})
               end,
               mode: :savepoint
             )

    assert Repo.aggregate(
             from(o in "email_outboxes", where: o.order_id == type(^order.id, Ecto.UUID)),
             :count
           ) == 0

    assert jobs(outbox_id) == []
  end

  test "missing recipient returns an error" do
    order =
      Order
      |> Ash.Changeset.for_create(:create, %{})
      |> Ash.create!(domain: Store.Orders, authorize?: false)

    assert {:ok, {:error, :missing_order_recipient}} =
             Repo.transaction(fn ->
               Store.Comms.enqueue_order_receipt_for_system(order.id, transactional?: true)
             end)
  end

  defp order! do
    user = TestFixtures.register_user!(email: TestFixtures.unique_email("jc365_receipt"))

    Order
    |> Ash.Changeset.for_create(:create, %{user_id: user.id})
    |> Ash.create!(domain: Store.Orders, authorize?: false)
  end

  defp jobs(outbox_id) do
    Repo.all(
      from j in Oban.Job,
        where:
          j.worker == ^Oban.Worker.to_string(DeliverEmailOutboxWorker) and
            fragment("?->>'email_outbox_id' = ?", j.args, ^outbox_id)
    )
  end
end
