defmodule OpenTrack.Accounts.Token.Changes.InvalidateSessionCache do
  @moduledoc """
  Immediately evicts affected session cache entries when tokens are revoked or expunged.
  """

  use Ash.Resource.Change

  alias Ash.{Changeset, DataLayer}
  alias OpenTrack.Accounts.SessionCache

  @impl true
  def atomic(changeset, opts, context) do
    {:ok, change(changeset, opts, context)}
  end

  @impl true
  def change(changeset, _opts, _context) do
    changeset =
      Changeset.after_action(changeset, fn changeset, record ->
        evict(changeset, record)
        {:ok, record}
      end)

    if DataLayer.in_transaction?(changeset.resource) do
      changeset
    else
      Changeset.after_transaction(changeset, fn
        changeset, {:ok, record} ->
          evict(changeset, record)
          {:ok, record}

        _changeset, result ->
          result
      end)
    end
  end

  defp evict(%{action: %{name: :revoke_all_stored_for_subject}} = changeset, record) do
    subject = Changeset.get_argument(changeset, :subject) || Map.get(record, :subject)
    SessionCache.delete_subject_tokens(subject)
    SessionCache.delete_token(Map.get(record, :jti))
  end

  defp evict(%{action: %{name: :expunge_expired}}, record) do
    SessionCache.delete_token(Map.get(record, :jti))
    SessionCache.sweep()
  end

  defp evict(_changeset, record) do
    SessionCache.delete_token(Map.get(record, :jti))
  end
end
