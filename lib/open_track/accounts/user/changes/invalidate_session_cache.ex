defmodule OpenTrack.Accounts.User.Changes.InvalidateSessionCache do
  @moduledoc """
  Immediately evicts cached session user structs when an account is updated or deleted.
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
      Changeset.after_action(changeset, fn _changeset, user ->
        SessionCache.delete_user(user)
        {:ok, user}
      end)

    if DataLayer.in_transaction?(changeset.resource) do
      changeset
    else
      Changeset.after_transaction(changeset, fn
        _changeset, {:ok, user} ->
          SessionCache.delete_user(user)
          {:ok, user}

        _changeset, result ->
          result
      end)
    end
  end
end
