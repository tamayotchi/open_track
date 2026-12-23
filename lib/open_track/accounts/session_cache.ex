defmodule OpenTrack.Accounts.SessionCache do
  @moduledoc """
  Short-lived ETS cache for verified session tokens and user structs.

  Avoids repeating identical SQLite lookups across the HTTP Plug, disconnected
  LiveView mount, WebSocket mount, and LiveView events/navigation while
  preserving instant invalidation via Ash resource hooks on token revocation
  and user updates.

  Negative results (invalid, expired, or revoked credentials) are never cached.
  """

  use GenServer

  alias OpenTrack.Accounts.User

  @table :open_track_session_cache
  @ttl_seconds 60
  @sweep_interval_ms :timer.seconds(60)

  @doc "Starts the supervised ETS cache owner."
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  end

  @doc "Looks up a cached, unexpired session token by JTI."
  def get_token(jti) when is_binary(jti) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{{:token, ^jti}, subject, expires_at_unix, cached_until}] <-
           :ets.lookup(tid, {:token, jti}) do
      now = System.system_time(:second)

      if now < expires_at_unix and now < cached_until do
        {:ok, {subject, expires_at_unix}}
      else
        :ets.delete(tid, {:token, jti})
        :miss
      end
    else
      _ -> :miss
    end
  end

  def get_token(_), do: :miss

  @doc "Caches a verified, unexpired session token for up to #{@ttl_seconds} seconds."
  def put_token(jti, subject, expires_at_unix)
      when is_binary(jti) and is_binary(subject) and is_integer(expires_at_unix) do
    now = System.system_time(:second)
    cached_until = min(expires_at_unix, now + @ttl_seconds)

    if cached_until > now do
      with_table(&:ets.insert(&1, {{:token, jti}, subject, expires_at_unix, cached_until}))
    end

    :ok
  end

  @doc "Immediately evicts a single session token by JTI."
  def delete_token(jti) when is_binary(jti) do
    with_table(&:ets.delete(&1, {:token, jti}))
  end

  def delete_token(_), do: :ok

  @doc "Immediately evicts all cached session tokens belonging to a subject."
  def delete_subject_tokens(subject) when is_binary(subject) do
    with_table(&:ets.match_delete(&1, {{:token, :_}, subject, :_, :_}))
  end

  def delete_subject_tokens(_), do: :ok

  @doc "Looks up a cached session user struct by JWT subject."
  def get_user(subject) when is_binary(subject) do
    with tid when tid != :undefined <- :ets.whereis(@table),
         [{{:user, ^subject}, %User{} = user, cached_until}] <-
           :ets.lookup(tid, {:user, subject}) do
      if System.system_time(:second) < cached_until do
        {:ok, user}
      else
        :ets.delete(tid, {:user, subject})
        :miss
      end
    else
      _ -> :miss
    end
  end

  def get_user(_), do: :miss

  @doc "Caches a verified session user struct for #{@ttl_seconds} seconds."
  def put_user(subject, %User{} = user) when is_binary(subject) do
    cached_until = System.system_time(:second) + @ttl_seconds
    with_table(&:ets.insert(&1, {{:user, subject}, user, cached_until}))
  end

  @doc "Immediately evicts a cached user struct by `%User{}` or subject string."
  def delete_user(%User{} = user) do
    user |> AshAuthentication.user_to_subject() |> delete_user()
  end

  def delete_user(subject) when is_binary(subject) do
    with_table(&:ets.delete(&1, {:user, subject}))
  end

  def delete_user(_), do: :ok

  @doc "Removes all expired entries from the ETS table."
  def sweep do
    now = System.system_time(:second)

    match_spec = [
      {{{:token, :_}, :_, :"$1", :"$2"}, [{:orelse, {:"=<", :"$1", now}, {:"=<", :"$2", now}}],
       [true]},
      {{{:user, :_}, :_, :"$1"}, [{:"=<", :"$1", now}], [true]}
    ]

    with_table(&:ets.select_delete(&1, match_spec))
  end

  @doc "Clears all cached tokens and users."
  def clear do
    with_table(&:ets.delete_all_objects/1)
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :set,
      :public,
      :named_table,
      read_concurrency: true,
      write_concurrency: true
    ])

    schedule_sweep()
    {:ok, %{}}
  end

  @impl true
  def handle_info(:sweep, state) do
    sweep()
    schedule_sweep()
    {:noreply, state}
  end

  defp with_table(fun) do
    case :ets.whereis(@table) do
      :undefined ->
        :ok

      tid ->
        fun.(tid)
        :ok
    end
  end

  defp schedule_sweep do
    Process.send_after(self(), :sweep, @sweep_interval_ms)
  end
end
