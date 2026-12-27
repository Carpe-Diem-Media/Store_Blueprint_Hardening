# Fixed DEV/TEST occurrence only. No application entrypoint or external proposal.
defmodule CommitProof do
  alias Store.Orders.{MembershipAllocationFingerprint, MembershipComponentTaxAllocation}
  alias Store.Pricing.{Evaluator, MembershipDiscountProvenance, MembershipOfferRevision}
  alias Store.Pricing.Contract.{Input, Line}
  alias Store.Repo

  @order "01940000-0000-7000-8000-000000000001"
  @revision "01940000-0000-7000-8000-000000000002"
  @occurrence "01940000-0000-7000-8000-000000000003"
  @component "01940000-0000-7000-8000-000000000005"
  @definition "01940000-0000-7000-8000-000000000006"
  @instance "01940000-0000-7000-8000-000000000007"
  @evaluation "01940000-0000-7000-8000-000000000008"
  @line "01940000-0000-7000-8000-000000000009"
  @subscription "01940000-0000-7000-8000-000000000010"
  @set "01940000-0000-7000-8000-000000000011"
  @child "01940000-0000-7000-8000-000000000012"
  @boundary ~U[2026-01-01 00:00:00.123400Z]

  def line_id, do: @line

  defp target(scope) do
    component = %{
      "component_key" => @instance,
      "kind" => "membership_access",
      "scope_key" => scope,
      "valid_from_at" => DateTime.to_iso8601(@boundary),
      "valid_until_at" => nil
    }

    {:ok, target} = MembershipAllocationFingerprint.target(@subscription, @boundary, [component])
    target
  end

  defp definition do
    %{
      id: @component,
      revision_id: @revision,
      definition_key: @definition,
      gross_minor: 100,
      discount_eligibility_key: "member",
      tax_treatment_key: "STANDARD"
    }
  end

  defp header do
    %{
      order_id: @order,
      occurrence_key: @occurrence,
      offer_revision_id: @revision,
      offer_fingerprint:
        MembershipOfferRevision.Fingerprint.compute("JC274", 1, "USD", [definition()]),
      target_fingerprint: target("fixture"),
      allocation_rule_version: "v1",
      currency: "USD"
    }
  end

  defp row do
    %{
      component_instance_id: @instance,
      offer_component_id: @component,
      evaluation_line_id: @evaluation,
      order_line_item_id: @line,
      gross_minor: 100,
      discount_minor: 0,
      net_minor: 100,
      tax_minor: 0
    }
  end

  defp pricing!(backend, header, frozen) do
    %{
      connection_id: ^backend,
      rows: [[@component, @definition, 100, "member", "STANDARD", @boundary]]
    } =
      Repo.query!(
        """
        SELECT c.id::text,c.definition_key::text,c.gross_minor,c.discount_eligibility_key,
               c.tax_treatment_key,o.tax_as_of AT TIME ZONE 'UTC'
        FROM public.membership_offer_revision_components c
        JOIN public.order_line_items l ON l.membership_offer_revision_id_snapshot=c.revision_id
        JOIN public.orders o ON o.id=l.order_id
        WHERE l.id=$1 AND o.items_subtotal_minor=100 AND o.grand_total_minor=100
          AND o.tax_total_minor=0 AND o.shipping_total_minor=0
          AND NOT EXISTS (SELECT FROM public.order_adjustments a WHERE a.order_id=o.id)
        """,
        [dump(@line)]
      )

    input = %Input{
      as_of: @boundary,
      currency: "USD",
      lines: [
        %Line{
          id: @evaluation,
          line_no: 1,
          sku_snapshot: "SKU",
          product_title_snapshot: "Membership",
          quantity: 1,
          unit_price_minor: 100,
          line_total_minor: 100
        }
      ]
    }

    {:ok, output} = Evaluator.evaluate(input)

    revision = %{
      id: @revision,
      status: "accepted",
      currency: "USD",
      offer_key: "JC274",
      revision: 1,
      fingerprint: header.offer_fingerprint
    }

    mapping = [%{line_id: @evaluation, definition_id: @component, instance_id: @instance}]

    {:ok,
     %{
       source: nil,
       rule_version: "membership-keyed-discount-v1",
       fingerprint: pricing,
       components: [
         %{
           instance_id: @instance,
           definition_id: @component,
           line_id: @evaluation,
           gross_minor: 100,
           discount_minor: 0
         }
       ]
     }} =
      MembershipDiscountProvenance.derive(input, output, revision, [definition()], mapping)

    %{"lines" => [%{"line_id" => @line, "net_minor" => 100, "tax_minor" => tax}]} = frozen

    {:ok, %{@instance => 0}} =
      MembershipComponentTaxAllocation.allocate([%{instance_id: @instance, net_minor: 100}], tax)

    pricing
  end

  def construct!(mode, backend, proposal, frozen) do
    h = header()
    true = proposal.offer_fingerprint == h.offer_fingerprint
    pricing = pricing!(backend, h, frozen)
    {:ok, allocation} = MembershipAllocationFingerprint.allocation(h, [row()])
    # The negative fixture changes only a header field checked by the deferred tax trigger.
    tax = if mode == :deferred, do: Map.put(frozen, "tax_enabled", false), else: frozen

    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_component_allocation_sets
          (id,order_id,offer_revision_id,occurrence_key,target_fingerprint,allocation_fingerprint,
           pricing_fingerprint,allocation_rule_version,currency,tax_context)
        VALUES ($1,$2,$3,$4,$5,$6,$7,'v1','USD',$8)
        """,
        [
          dump(@set),
          dump(@order),
          dump(@revision),
          dump(@occurrence),
          h.target_fingerprint,
          allocation,
          pricing,
          tax
        ]
      )

    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        INSERT INTO public.order_line_component_allocations
          (id,allocation_set_id,order_line_item_id,offer_component_id,component_instance_id,evaluation_line_id,
           gross_minor,discount_minor,net_minor,tax_minor)
        VALUES ($1,$2,$3,$4,$5,$6,100,0,100,0)
        """,
        Enum.map([@child, @set, @line, @component, @instance, @evaluation], &dump/1)
      )

    %{connection_id: ^backend, num_rows: 1} =
      Repo.query!(
        """
        UPDATE public.order_line_component_allocation_sets SET accepted_at=now()
        WHERE id=$1 AND accepted_at IS NULL
        """,
        [dump(@set)]
      )
  end

  def replay!(backend) do
    # Only immutable accepted evidence is read on this fresh read-only session.
    %{connection_id: ^backend, rows: [[set, child, offer]]} =
      Repo.query!(
        """
        SELECT to_jsonb(s),to_jsonb(a),r.fingerprint
          FROM public.order_line_component_allocation_sets s
          JOIN public.order_line_component_allocations a ON a.allocation_set_id=s.id
          JOIN public.membership_offer_revisions r ON r.id=s.offer_revision_id
          WHERE s.order_id=$1 AND s.occurrence_key=$2 AND s.accepted_at IS NOT NULL
        """,
        [dump(@order), dump(@occurrence)]
      )

    stored = {set, child, offer}
    h = header()
    proposed = row()
    {:ok, ^set, ^child} = resolve(stored, h, proposed)
    :conflict = resolve(stored, %{h | target_fingerprint: target("changed")}, proposed)

    :conflict =
      resolve(stored, h, %{proposed | evaluation_line_id: "01940000-0000-7000-8000-000000000013"})
  end

  defp resolve({set, child, offer}, h, proposed) do
    {:ok, allocation} = MembershipAllocationFingerprint.allocation(h, [proposed])
    expected = h |> Map.delete(:offer_fingerprint) |> Map.put(:allocation_fingerprint, allocation)

    if offer == h.offer_fingerprint and matches?(set, expected) and matches?(child, proposed),
      do: {:ok, set, child},
      else: :conflict
  end

  defp matches?(stored, fields),
    do: Enum.all?(fields, fn {key, value} -> stored[Atom.to_string(key)] == value end)

  defp dump(id), do: Ecto.UUID.dump!(id)
end
