defmodule Store.Orders.MembershipFullCharge do
  @moduledoc """
  Build an internal occurrence when the charge covers the entire target.

  This checks identity coverage only. It cannot authorize a composition change
  or select a chargeable subset. Commerce must still verify the accepted offer,
  persisted lines and monetary evidence under the protected transaction.
  """

  alias Store.Orders.{MembershipAllocationFingerprint, MembershipOccurrence}

  @enforce_keys [
    :subscription_id,
    :effective_at,
    :components,
    :order_id,
    :occurrence_key,
    :offer_revision_id,
    :offer_fingerprint,
    :mappings
  ]
  defstruct @enforce_keys

  @type t :: %__MODULE__{
          subscription_id: String.t(),
          effective_at: DateTime.t(),
          components: [map()],
          order_id: String.t(),
          occurrence_key: String.t(),
          offer_revision_id: String.t(),
          offer_fingerprint: String.t(),
          mappings: [MembershipOccurrence.Mapping.t()]
        }

  @invalid {:error, :invalid_membership_full_charge}

  @doc "Derive the full target independently of the offer and its charge mappings."
  @spec to_occurrence(t()) ::
          {:ok, MembershipOccurrence.t()} | {:error, :invalid_membership_full_charge}
  def to_occurrence(%__MODULE__{effective_at: %DateTime{utc_offset: 0, std_offset: 0}} = charge) do
    with true <- MapSet.new(Map.keys(charge)) == MapSet.new([:__struct__ | @enforce_keys]),
         {:ok, target} <-
           MembershipAllocationFingerprint.target(
             charge.subscription_id,
             charge.effective_at,
             charge.components
           ),
         proposal = %MembershipOccurrence{
           order_id: charge.order_id,
           occurrence_key: charge.occurrence_key,
           offer_revision_id: charge.offer_revision_id,
           offer_fingerprint: charge.offer_fingerprint,
           target_fingerprint: target,
           allocation_rule_version: "v1",
           mappings: charge.mappings
         },
         :ok <- MembershipOccurrence.validate(proposal),
         true <- full_coverage?(charge) do
      {:ok, proposal}
    else
      _ -> @invalid
    end
  end

  def to_occurrence(_), do: @invalid

  # Both validators already enforce uniqueness. Compare UUID identities using
  # the same normalization as the v2 descriptor codec.
  defp full_coverage?(charge) do
    MapSet.new(charge.components, &Ecto.UUID.cast!(&1["component_key"])) ==
      MapSet.new(charge.mappings, & &1.component_instance_id)
  end
end
