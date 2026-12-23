defmodule Store.Workers.ProcessRefundWebhookReceiptWorkerTest do
  use Store.DataCase, async: false
  use Oban.Testing, repo: Store.DirectRepo

  import Ash.Expr
  require Ash.Query

  alias Store.Comms.EmailOutbox
  alias Store.Orders.{Order, OrderLineItem, RefundAdjustment}
  alias Store.Payments.{PaymentIntent, Refund, RefundAttempt, WebhookReceipt}
  alias Store.Support.Errors.Error
  alias Store.Support.Time
  alias Store.TestFixtures
  alias Store.Workers.ProcessRefundWebhookReceiptWorker

  setup do
    previous = Application.get_env(:store, :payments, [])

    on_exit(fn ->
      Application.put_env(:store, :payments, previous)
    end)

    :ok
  end

  describe "Paystack and Stripe refund isolation" do
    setup do
      Application.put_env(:store, :payments, enabled_providers: [:stripe, :paystack])
      %{order: order, payment_intent: intent} = create_refundable_order_fixture!(:paystack)
      attrs = refund_request_attrs(order.id, intent.id, 10_000, "refund_isolation")
      %{attrs: %{attrs | provider: :paystack, currency: "ZAR"}, order: order}
    end

    test "request provider must match the captured intent", %{attrs: attrs} do
      assert {:error, %Error{code: "REFUND_NOT_ALLOWED"}} = request(%{attrs | provider: :stripe})
      assert {:ok, refund} = request(attrs)
      assert refund.provider == :paystack
    end

    test "a request key cannot replay a different purchase", %{attrs: attrs} do
      assert {:ok, refund} = request(attrs)
      %{order: other, payment_intent: intent} = create_refundable_order_fixture!(:paystack)

      other_request =
        Map.merge(attrs, %{
          order_id: other.id,
          payment_intent_id: intent.id,
          idempotency_key: refund.idempotency_key
        })

      assert {:error, %Error{code: "IDEMPOTENCY_KEY_REUSE_MISMATCH"}} = request(other_request)
      assert {:ok, %{id: id}} = request(attrs)
      assert id == refund.id
    end

    test "a legacy refund with the wrong provider cannot settle the captured payment", %{
      attrs: attrs,
      order: order
    } do
      assert {:ok, refund} = request(attrs)
      Repo.query!("UPDATE refunds SET provider = 'stripe' WHERE id = $1::text::uuid", [refund.id])

      receipt =
        create_refund_webhook_receipt!(:stripe, %{
          "event_type" => "refund.succeeded",
          "provider_event_id" => "evt_legacy_provider",
          "refund" => %{"idempotency_key" => refund.idempotency_key, "id" => "re_legacy"}
        })

      assert {:error, %Error{code: "NOT_FOUND"}} =
               perform_job(ProcessRefundWebhookReceiptWorker, %{
                 "webhook_receipt_id" => receipt.id
               })

      assert fetch_refund!(refund.id).state == refund.state
      assert fetch_order!(order.id).state == :paid
      refute Repo.get_by(RefundAttempt, refund_id: refund.id)
    end

    test "Stripe cannot complete a Paystack refund by either identifier", %{
      attrs: attrs,
      order: order
    } do
      assert {:ok, refund} = request(attrs)

      submitted =
        refund
        |> Ash.Changeset.for_update(
          :mark_submitted,
          %{provider_refund_id: "re_shared", submitted_at: DateTime.utc_now()},
          context: %{system?: true}
        )
        |> Ash.update!(domain: Store.Payments, authorize?: false, context: %{system?: true})

      for {event, fields} <- [
            {"by_key", %{"idempotency_key" => refund.idempotency_key, "id" => "re_other"}},
            {"by_id", %{"id" => "re_shared"}}
          ] do
        receipt =
          create_refund_webhook_receipt!(:stripe, %{
            "event_type" => "refund.succeeded",
            "provider_event_id" => event,
            "refund" => fields
          })

        assert {:error, %Error{code: "NOT_FOUND"}} =
                 perform_job(ProcessRefundWebhookReceiptWorker, %{
                   "webhook_receipt_id" => receipt.id
                 })

        assert fetch_refund!(refund.id).state == submitted.state
        assert fetch_order!(order.id).state == :paid
        refute Repo.get_by(RefundAttempt, refund_id: refund.id)
      end
    end
  end

  defp request(attrs),
    do: Store.Payments.request_refund(attrs, context: %{system?: true}, authorize?: false)

  describe "refund adjustment recovery" do
    setup do
      %{order: order, payment_intent: intent} = create_refundable_order_fixture!()
      assert {:ok, refund} = request(refund_request_attrs(order.id, intent.id, 10_000, "full"))
      %{refund: refund, order: order}
    end

    test "an adjustment failure rolls back success and the same receipt can retry", %{
      refund: refund,
      order: order
    } do
      receipt = success_receipt(refund, "evt_adjustment_retry")

      Repo.query!("""
      CREATE FUNCTION pg_temp.reject_adjustment() RETURNS trigger LANGUAGE plpgsql AS $$
      BEGIN
        IF NEW.refund_id::text = '#{refund.id}' AND current_setting('store.reject_adjustment') = 'on' THEN
          RAISE EXCEPTION 'injected adjustment failure';
        END IF;
        RETURN NEW;
      END;
      $$
      """)

      Repo.query!(
        "CREATE TRIGGER reject_adjustment BEFORE INSERT ON refund_adjustments FOR EACH ROW EXECUTE FUNCTION pg_temp.reject_adjustment()"
      )

      Repo.query!("SET LOCAL store.reject_adjustment = 'on'")

      assert {:error, _} =
               perform_job(ProcessRefundWebhookReceiptWorker, %{
                 "webhook_receipt_id" => receipt.id
               })

      assert fetch_refund!(refund.id).state == :requested
      assert fetch_order!(order.id).state == :paid
      refute Repo.get_by(RefundAdjustment, refund_id: refund.id)
      Repo.query!("SET LOCAL store.reject_adjustment = 'off'")

      assert :ok =
               perform_job(ProcessRefundWebhookReceiptWorker, %{
                 "webhook_receipt_id" => receipt.id
               })

      assert fetch_refund!(refund.id).state == :succeeded
      assert fetch_order!(order.id).state == :refunded
      assert Repo.get_by!(RefundAdjustment, refund_id: refund.id).amount_minor == -10_000
    end

    test "replayed failure and conflicting success cannot create an adjustment", %{
      refund: refund,
      order: order
    } do
      for event <- ["evt_failed", "evt_failed_again"] do
        receipt =
          create_refund_webhook_receipt!(:stripe, %{
            "event_type" => "refund.failed",
            "provider_event_id" => event,
            "refund" => %{"id" => "re_adjustment", "idempotency_key" => refund.idempotency_key}
          })

        assert :ok =
                 perform_job(ProcessRefundWebhookReceiptWorker, %{
                   "webhook_receipt_id" => receipt.id
                 })
      end

      conflict = success_receipt(refund, "evt_conflicting_success")

      assert {:error, %Error{code: "PAYMENT_OUTCOME_UNRESOLVED"}} =
               perform_job(ProcessRefundWebhookReceiptWorker, %{
                 "webhook_receipt_id" => conflict.id
               })

      assert fetch_receipt!(conflict.id).processing_status == "failed"
      assert fetch_refund!(refund.id).state == :failed
      assert fetch_order!(order.id).state == :paid
      refute Repo.get_by(RefundAdjustment, refund_id: refund.id)
    end

    test "replaying a processed success repairs only the original missing adjustment", %{
      refund: refund
    } do
      event = "evt_processed_repair"
      receipt = success_receipt(refund, event)
      processed_at = DateTime.utc_now()

      refund
      |> Ash.Changeset.for_update(
        :mark_succeeded,
        %{provider_refund_id: "re_adjustment", finalized_at: processed_at},
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Payments, authorize?: false)

      attempt =
        RefundAttempt
        |> Ash.Changeset.for_create(
          :record,
          %{
            refund_id: refund.id,
            provider: :stripe,
            provider_event_id: event,
            provider_event_key: "stripe:" <> event,
            provider_refund_id: "re_adjustment",
            outcome: "succeeded",
            sequence_no: 1
          },
          context: %{system?: true}
        )
        |> Ash.create!(domain: Store.Payments, authorize?: false)

      receipt
      |> Ash.Changeset.for_update(:mark_processed, %{processed_at: processed_at},
        context: %{system?: true}
      )
      |> Ash.update!(domain: Store.Payments, authorize?: false)

      refute Repo.get_by(RefundAdjustment, refund_id: refund.id)

      ids =
        for _ <- 1..2 do
          assert :ok =
                   perform_job(ProcessRefundWebhookReceiptWorker, %{
                     "webhook_receipt_id" => receipt.id
                   })

          adjustment = Repo.get_by!(RefundAdjustment, refund_id: refund.id)
          assert adjustment.amount_minor == -refund.requested_amount_minor
          assert adjustment.order_id == refund.order_id
          assert adjustment.currency == refund.currency
          assert Repo.get!(WebhookReceipt, receipt.id).processed_at == processed_at
          assert Repo.get_by!(RefundAttempt, refund_id: refund.id).id == attempt.id
          refute Repo.get_by(EmailOutbox, refund_id: refund.id, template_kind: :refund_processed)
          adjustment.id
        end

      assert [id, id] = ids
    end

    test "a historical success missing its adjustment is repaired exactly once", %{
      refund: refund,
      order: order
    } do
      finalized =
        refund
        |> Ash.Changeset.for_update(
          :mark_succeeded,
          %{provider_refund_id: "re_adjustment", finalized_at: DateTime.utc_now()},
          context: %{system?: true}
        )
        |> Ash.update!(domain: Store.Payments, authorize?: false, context: %{system?: true})

      refute Repo.get_by(RefundAdjustment, refund_id: refund.id)

      ids =
        for event <- ["evt_repair", "evt_replayed"] do
          receipt = success_receipt(refund, event)

          assert :ok =
                   perform_job(ProcessRefundWebhookReceiptWorker, %{
                     "webhook_receipt_id" => receipt.id
                   })

          adjustment = Repo.get_by!(RefundAdjustment, refund_id: refund.id)
          assert adjustment.order_id == order.id
          assert adjustment.currency == refund.currency
          assert adjustment.amount_minor == -refund.requested_amount_minor
          assert fetch_refund!(refund.id).finalized_at == finalized.finalized_at
          adjustment.id
        end

      assert [id, id] = ids
      assert fetch_order!(order.id).state == :refunded
    end
  end

  defp success_receipt(refund, event) do
    create_refund_webhook_receipt!(:stripe, %{
      "event_type" => "refund.succeeded",
      "provider_event_id" => event,
      "refund" => %{"id" => "re_adjustment", "idempotency_key" => refund.idempotency_key}
    })
  end

  test "missing refund stays retryable with its evidence" do
    receipt =
      create_refund_webhook_receipt!(:stripe, %{
        "event_type" => "refund.succeeded",
        "provider_event_id" => "evt_refund_missing_retry",
        "refund" => %{"id" => "re_missing_retry"}
      })

    assert {:error, %Error{code: "NOT_FOUND"}} =
             perform_job(ProcessRefundWebhookReceiptWorker, %{"webhook_receipt_id" => receipt.id})

    failed = fetch_receipt!(receipt.id)
    assert failed.processing_status == "failed"
    assert failed.error_code == "NOT_FOUND"
    assert failed.raw_body == receipt.raw_body
  end

  test "worker is replay-safe and marks order refunded only at refundable threshold" do
    %{order: order, payment_intent: payment_intent} = create_refundable_order_fixture!()

    admin = TestFixtures.register_user!(email: TestFixtures.unique_email("admin_refund_worker"))
    _admin_role = TestFixtures.assign_role!(admin, :admin)

    context = %{step_up_at_mono_usec: Time.now_mono_usec()}

    assert {:ok, refund_a} =
             Store.Payments.request_refund(
               refund_request_attrs(order.id, payment_intent.id, 4000, "worker_refund_a"),
               actor: admin,
               context: context
             )

    assert {:ok, refund_b} =
             Store.Payments.request_refund(
               refund_request_attrs(order.id, payment_intent.id, 6000, "worker_refund_b"),
               actor: admin,
               context: context
             )

    assert 2 ==
             EmailOutbox
             |> Ash.Query.filter(
               expr(template_kind == :refund_requested and order_id == ^order.id)
             )
             |> Ash.count!(domain: Store.Comms, authorize?: false, context: %{system?: true})

    receipt_a =
      create_refund_webhook_receipt!(
        "stripe",
        %{
          "event_type" => "refund.succeeded",
          "provider_event_id" => "evt_refund_success_001",
          "refund" => %{
            "id" => "re_provider_001",
            "idempotency_key" => refund_a.idempotency_key
          }
        }
      )

    assert :ok =
             perform_job(ProcessRefundWebhookReceiptWorker, %{
               "webhook_receipt_id" => receipt_a.id
             })

    assert fetch_refund!(refund_a.id).state == :succeeded
    assert fetch_order!(order.id).state == :paid

    assert :ok =
             perform_job(ProcessRefundWebhookReceiptWorker, %{
               "webhook_receipt_id" => receipt_a.id
             })

    attempt_count =
      RefundAttempt
      |> Ash.Query.filter(expr(provider_event_key == "stripe:evt_refund_success_001"))
      |> Ash.count!(domain: Store.Payments, authorize?: false)

    assert attempt_count == 1

    assert 1 ==
             EmailOutbox
             |> Ash.Query.filter(
               expr(refund_id == ^refund_a.id and template_kind == :refund_processed)
             )
             |> Ash.count!(domain: Store.Comms, authorize?: false, context: %{system?: true})

    receipt_b =
      create_refund_webhook_receipt!(
        "stripe",
        %{
          "event_type" => "refund.succeeded",
          "provider_event_id" => "evt_refund_success_002",
          "refund" => %{
            "id" => "re_provider_002",
            "idempotency_key" => refund_b.idempotency_key
          }
        }
      )

    assert :ok =
             perform_job(ProcessRefundWebhookReceiptWorker, %{
               "webhook_receipt_id" => receipt_b.id
             })

    assert fetch_refund!(refund_b.id).state == :succeeded
    assert fetch_order!(order.id).state == :refunded

    assert 2 ==
             EmailOutbox
             |> Ash.Query.filter(
               expr(template_kind == :refund_processed and order_id == ^order.id)
             )
             |> Ash.count!(domain: Store.Comms, authorize?: false, context: %{system?: true})
  end

  test "worker marks disabled provider receipts as failed without processing transitions" do
    Application.put_env(:store, :payments,
      enabled_providers: [],
      stripe: [webhook_secret: "whsec_test_only_change_me"]
    )

    receipt =
      create_refund_webhook_receipt!(
        :stripe,
        %{
          "event_type" => "refund.succeeded",
          "provider_event_id" => "evt_refund_disabled_001",
          "refund" => %{
            "id" => "re_disabled_001",
            "idempotency_key" => "refund_disabled_key"
          }
        }
      )

    assert {:error, %Error{code: "PAYMENT_PROVIDER_DISABLED"}} =
             perform_job(ProcessRefundWebhookReceiptWorker, %{
               "webhook_receipt_id" => receipt.id
             })

    updated_receipt = fetch_receipt!(receipt.id)
    assert updated_receipt.processing_status == "failed"
    assert updated_receipt.error_code == "PAYMENT_PROVIDER_DISABLED"
  end

  defp create_refundable_order_fixture!(provider \\ :stripe) do
    customer =
      TestFixtures.register_user!(email: TestFixtures.unique_email("phase23_refund_customer"))

    order = create_order!(customer.id)
    paid_order = mark_order_paid!(order)
    currency = if provider == :paystack, do: "ZAR", else: "USD"
    payment_intent = create_succeeded_payment_intent!(paid_order.id, 10_000, currency, provider)
    create_order_snapshot_line_item!(paid_order.id, 10_000, currency)

    %{order: paid_order, payment_intent: payment_intent}
  end

  defp create_order!(user_id) do
    Order
    |> Ash.Changeset.for_create(:create, %{order_ref: unique_order_ref(), user_id: user_id})
    |> Ash.create!(domain: Store.Orders, authorize?: false)
  end

  defp mark_order_paid!(order) do
    order
    |> Ash.Changeset.for_update(:mark_paid, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Orders, authorize?: false, context: %{system?: true})
  end

  defp create_succeeded_payment_intent!(order_id, amount_received_minor, currency, provider) do
    intent =
      PaymentIntent
      |> Ash.Changeset.for_create(:create, %{
        order_id: order_id,
        amount_received_minor: amount_received_minor,
        currency: currency,
        provider: provider
      })
      |> Ash.create!(domain: Store.Payments, authorize?: false)

    submitted_intent =
      intent
      |> Ash.Changeset.for_update(:submit, %{}, context: %{system?: true})
      |> Ash.update!(domain: Store.Payments, authorize?: false, context: %{system?: true})

    submitted_intent
    |> Ash.Changeset.for_update(:mark_succeeded, %{}, context: %{system?: true})
    |> Ash.update!(domain: Store.Payments, authorize?: false, context: %{system?: true})
  end

  defp create_order_snapshot_line_item!(order_id, net_line_total_minor, currency) do
    OrderLineItem
    |> Ash.Changeset.for_create(:create, %{
      order_id: order_id,
      line_no: 1,
      currency: currency,
      quantity: 1,
      unit_price_minor: net_line_total_minor,
      line_total_minor: net_line_total_minor,
      sku_snapshot: "SKU-REFUND-WORKER-1",
      product_title_snapshot: "Refund Worker Product",
      variant_title_snapshot: "Default",
      discount_allocated_minor: 0,
      net_line_total_minor: net_line_total_minor
    })
    |> Ash.create!(domain: Store.Orders, authorize?: false)
  end

  defp create_refund_webhook_receipt!(provider, payload) do
    WebhookReceipt
    |> Ash.Changeset.for_create(
      :ingest,
      %{
        provider: provider,
        provider_event_id: payload["provider_event_id"],
        event_type: payload["event_type"],
        raw_body: Jason.encode!(payload),
        headers: %{"content-type" => ["application/json"]}
      }
    )
    |> Ash.create!(domain: Store.Payments, authorize?: false)
  end

  defp fetch_refund!(id) do
    assert {:ok, [refund]} =
             Refund
             |> Ash.Query.filter(expr(id == ^id))
             |> Ash.read(domain: Store.Payments, authorize?: false)

    refund
  end

  defp fetch_order!(id) do
    assert {:ok, [order]} =
             Order
             |> Ash.Query.filter(expr(id == ^id))
             |> Ash.read(domain: Store.Orders, authorize?: false)

    order
  end

  defp refund_request_attrs(order_id, payment_intent_id, amount_minor, reason) do
    %{
      order_id: order_id,
      payment_intent_id: payment_intent_id,
      requested_amount_minor: amount_minor,
      currency: "USD",
      provider: :stripe,
      reason: reason,
      line_item_ids: []
    }
  end

  defp unique_order_ref do
    "ORDRFNWRK#{System.unique_integer([:positive])}"
  end

  defp fetch_receipt!(id) do
    assert {:ok, [receipt]} =
             WebhookReceipt
             |> Ash.Query.filter(expr(id == ^id))
             |> Ash.read(domain: Store.Payments, authorize?: false)

    receipt
  end
end
