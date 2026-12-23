defmodule OpenTrackWeb.UserAuth do
  @moduledoc """
  Our browser-session integration, kept explicit as a learning exercise.

  AshAuthentication still owns password hashing, JWT verification, token storage,
  and revocation. This module connects those primitives to Plug and LiveView.
  See `docs/authentication.md` for the HTTP → WebSocket lifecycle.
  """

  import Plug.Conn

  alias AshAuthentication.{Info, Jwt, TokenResource}
  alias AshAuthentication.Jwt.Config, as: JwtConfig
  alias AshAuthentication.Plug.Helpers
  alias AshAuthentication.Strategy.RememberMe.Plug.Helpers, as: RememberMe
  alias OpenTrack.Accounts.{SessionCache, Token, User}

  @session_key "user_token"

  @doc "Load the HTTP actor after Plug has fetched the signed cookie session."
  def fetch_current_user(conn, _opts) do
    user = user_from_session(get_session(conn))

    # Refresh the persistent cookie even when the session contents are unchanged.
    # Only verified sessions are renewed; JWT expiry and revocation still apply.
    conn =
      if user,
        do: configure_session(conn, renew: true),
        else: delete_session(conn, @session_key)

    assign(conn, :current_user, user)
  end

  @doc "Load a user from a session, including on a new LiveView WebSocket connection."
  def user_from_session(session) do
    with {:ok, subject} <- verify_session_token(session[@session_key]),
         {:ok, user} <- fetch_user_by_subject(subject) do
      user
    else
      _ -> nil
    end
  end

  @doc "Recheck mounted views: a valid signature alone does not prove a session is still active."
  def valid_session?(token, %User{} = user) do
    case verify_session_token(token) do
      {:ok, subject} -> subject == AshAuthentication.user_to_subject(user)
      :error -> false
    end
  end

  def valid_session?(_token, _user), do: false

  # Only trusted server code builds this context. Request parameters must never
  # be merged into it: AshAuthentication's policies recognize this interaction.
  def password_context do
    %{
      strategy: Info.strategy!(User, :password),
      private: %{ash_authentication?: true}
    }
  end

  @doc "Write the session in an HTTP response; a LiveView event cannot set a cookie."
  def log_in_user(conn, %User{} = user) do
    conn
    |> renew_session()
    |> put_session(@session_key, user.__metadata__.token)
    |> maybe_put_remember_me_cookie(user)
  end

  @doc "Revoke server-side credentials before forgetting the browser session."
  def log_out_user(conn) do
    session_token = get_session(conn, @session_key)

    conn =
      conn
      |> RememberMe.delete_all_remember_me_cookies(:open_track)
      |> Helpers.revoke_bearer_tokens(:open_track)
      |> Helpers.revoke_session_tokens(:open_track)
      |> renew_session()

    evict_session_token(session_token)
    conn
  end

  defp verify_session_token(token) when is_binary(token) do
    with {:ok, %{"sub" => subject, "jti" => jti, "exp" => exp} = claims}
         when is_binary(subject) and byte_size(subject) > 0 and
                is_binary(jti) and byte_size(jti) > 0 and
                is_integer(exp) and not is_map_key(claims, "act") <-
           verify_jwt_claims(token),
         true <- Map.get(claims, "purpose", "user") == "user",
         :ok <- verify_persisted_token(jti, subject, exp) do
      {:ok, subject}
    else
      _ -> :error
    end
  end

  defp verify_session_token(_), do: :error

  defp verify_jwt_claims(token) do
    signer = JwtConfig.token_signer(User)
    defaults = JwtConfig.default_claims(User) |> Map.delete("jti")

    with {:ok, claims} <- Joken.verify(token, signer),
         {:ok, claims} <- Joken.validate(defaults, claims, User) do
      {:ok, claims}
    else
      _ -> :error
    end
  end

  defp verify_persisted_token(jti, subject, exp) do
    case SessionCache.get_token(jti) do
      {:ok, {^subject, _expires_at_unix}} ->
        :ok

      {:ok, _other_subject} ->
        :error

      :miss ->
        verify_persisted_token_from_db(jti, subject, exp)
    end
  end

  defp verify_persisted_token_from_db(jti, subject, exp) do
    # Short-lived sign-in tokens and remember-me tokens are not sessions.
    # Logout changes the stored purpose to "revocation". Because jti is the
    # primary key of `tokens`, requiring a persisted unexpired "user" record
    # proves the token is active and unrevoked in a single SQL query.
    case TokenResource.Actions.get_token(Token, %{jti: jti, purpose: "user"}) do
      {:ok, [%{subject: ^subject, expires_at: expires_at}]} ->
        expires_at_unix = min(exp, DateTime.to_unix(expires_at))

        if expires_at_unix > System.system_time(:second) do
          SessionCache.put_token(jti, subject, expires_at_unix)
          :ok
        else
          :error
        end

      _ ->
        :error
    end
  end

  defp fetch_user_by_subject(subject) do
    case SessionCache.get_user(subject) do
      {:ok, %User{} = user} ->
        {:ok, user}

      :miss ->
        case AshAuthentication.subject_to_user(subject, User) do
          {:ok, %User{} = user} ->
            SessionCache.put_user(subject, user)
            {:ok, user}

          _ ->
            :error
        end
    end
  end

  defp evict_session_token(token) when is_binary(token) do
    case Jwt.peek(token) do
      {:ok, %{"jti" => jti}} when is_binary(jti) -> SessionCache.delete_token(jti)
      _ -> :ok
    end
  end

  defp evict_session_token(_), do: :ok

  defp renew_session(conn) do
    # Rotate the CSRF state as well as the session; don't carry an anonymous
    # browser's session contents into the authenticated session.
    Plug.CSRFProtection.delete_csrf_token()

    conn
    |> configure_session(renew: true)
    |> clear_session()
  end

  defp maybe_put_remember_me_cookie(conn, user) do
    case user.__metadata__ do
      %{remember_me: %{cookie_name: name} = options} ->
        RememberMe.put_remember_me_cookie(conn, to_string(name), options)

      _ ->
        conn
    end
  end
end
