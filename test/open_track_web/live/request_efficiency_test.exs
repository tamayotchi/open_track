defmodule OpenTrackWeb.RequestEfficiencyTest do
  use OpenTrackWeb.ConnCase

  import OpenTrack.Fixtures
  import Phoenix.LiveViewTest

  alias AshAuthentication.{Jwt, TokenResource}
  alias OpenTrack.{Accounts, Food}
  alias OpenTrack.Accounts.{SessionCache, Token, User}
  alias OpenTrackWeb.UserAuth

  setup do
    SessionCache.clear()
    :ok
  end

  describe "single-query JWT verification and ETS session cache" do
    test "cold token check runs one token query and warm checks run zero SQL queries" do
      owner = user()
      token = owner.__metadata__.token

      {valid?, cold_queries} = capture_queries(fn -> UserAuth.valid_session?(token, owner) end)
      assert valid?
      assert length(cold_queries) == 1
      assert hd(cold_queries) =~ ~s(FROM "tokens")

      {warm_valid?, warm_valid_queries} =
        capture_queries(fn -> UserAuth.valid_session?(token, owner) end)

      assert warm_valid?
      assert warm_valid_queries == []

      # First user_from_session hits users table once (token is already warm in ETS).
      {loaded_user, first_user_queries} =
        capture_queries(fn -> UserAuth.user_from_session(%{"user_token" => token}) end)

      assert loaded_user.id == owner.id
      assert length(first_user_queries) == 1
      assert hd(first_user_queries) =~ ~s(FROM "users")

      # Subsequent user_from_session hits ETS with 0 SQL queries.
      {cached_user, warm_user_queries} =
        capture_queries(fn -> UserAuth.user_from_session(%{"user_token" => token}) end)

      assert cached_user.id == owner.id
      assert warm_user_queries == []
    end

    test "negative verification results are never cached" do
      owner = user()

      {:ok, unstored, %{"jti" => jti}} =
        Joken.generate_and_sign(
          Jwt.Config.default_claims(User),
          %{"sub" => AshAuthentication.user_to_subject(owner)},
          Jwt.Config.token_signer(User)
        )

      refute UserAuth.valid_session?(unstored, owner)
      assert :miss == SessionCache.get_token(jti)

      # Storing the token afterwards immediately makes it valid without stale negative cache.
      assert :ok =
               TokenResource.Actions.store_token(Token, %{
                 "token" => unstored,
                 "purpose" => "user"
               })

      assert UserAuth.valid_session?(unstored, owner)
    end

    test "TokenResource.Actions.revoke immediately invalidates cached sessions and mounted LiveViews",
         %{conn: conn} do
      owner = user()
      token = owner.__metadata__.token
      signed_in = log_in(conn, owner)

      # Warm ETS via mounted LiveViews.
      {:ok, settings_view, _} = live(signed_in, "/app/account/settings")
      {:ok, home_view, _} = live(signed_in, "/app")
      assert UserAuth.valid_session?(token, owner)
      assert UserAuth.user_from_session(%{"user_token" => token}).id == owner.id

      assert :ok = TokenResource.Actions.revoke(Token, token)

      refute UserAuth.valid_session?(token, owner)
      refute UserAuth.user_from_session(%{"user_token" => token})

      # Both handle_event and live_patch immediately reject the revoked session.
      render_submit(settings_view, "save-targets", %{"targets" => %{"target_weight_kg" => "70"}})
      assert_redirect(settings_view, "/users/log-in")

      render_patch(home_view, "/app?range=30")
      assert_redirect(home_view, "/users/log-in")
    end

    test "DELETE /users/log-out immediately invalidates cached sessions and mounted LiveViews", %{
      conn: conn
    } do
      owner = user()
      token = owner.__metadata__.token
      signed_in = log_in(conn, owner)

      {:ok, view, _} = live(signed_in, "/app/account/settings")
      assert {true, []} = capture_queries(fn -> UserAuth.valid_session?(token, owner) end)

      delete(signed_in, "/users/log-out")

      refute UserAuth.valid_session?(token, owner)
      refute UserAuth.user_from_session(%{"user_token" => token})

      render_submit(view, "save-targets", %{"targets" => %{"target_weight_kg" => "70"}})
      assert_redirect(view, "/users/log-in")
    end

    test "revoke_jti, revoke_all_stored_for_subject, and expunge_expired evict cached tokens" do
      alice = user()
      bob = user()
      alice_token_1 = alice.__metadata__.token
      {:ok, alice_token_2, %{"jti" => jti_2}} = Jwt.token_for_user(alice)
      bob_token = bob.__metadata__.token
      alice_subject = AshAuthentication.user_to_subject(alice)

      assert UserAuth.valid_session?(alice_token_1, alice)
      assert UserAuth.valid_session?(alice_token_2, alice)
      assert UserAuth.valid_session?(bob_token, bob)

      # revoke_jti immediately invalidates only the revoked JTI.
      assert :ok = TokenResource.Actions.revoke_jti(Token, jti_2, alice_subject)
      refute UserAuth.valid_session?(alice_token_2, alice)
      assert {true, []} = capture_queries(fn -> UserAuth.valid_session?(alice_token_1, alice) end)

      # revoke_all_stored_for_subject immediately invalidates all tokens for alice, not bob.
      {:ok, alice_token_3, _} = Jwt.token_for_user(alice)
      assert UserAuth.valid_session?(alice_token_3, alice)

      assert %{status: :success} =
               Ash.bulk_update(
                 Token,
                 :revoke_all_stored_for_subject,
                 %{subject: alice_subject},
                 domain: Accounts,
                 context: %{private: %{ash_authentication?: true}},
                 strategy: [:atomic, :atomic_batches, :stream],
                 return_errors?: true
               )

      refute UserAuth.valid_session?(alice_token_1, alice)
      refute UserAuth.valid_session?(alice_token_3, alice)
      assert {true, []} = capture_queries(fn -> UserAuth.valid_session?(bob_token, bob) end)

      # expunge_expired removes expired records cleanly, evicts them from ETS, and preserves valid sessions.
      {:ok, _expired, %{"jti" => expired_jti}} =
        Jwt.token_for_user(bob, %{"exp" => System.system_time(:second) - 60})

      SessionCache.put_token(
        expired_jti,
        AshAuthentication.user_to_subject(bob),
        System.system_time(:second) + 60
      )

      assert {:ok, _} = SessionCache.get_token(expired_jti)
      assert :ok = TokenResource.Actions.expunge_expired(Token)
      assert :miss == SessionCache.get_token(expired_jti)
      assert {:ok, []} = TokenResource.Actions.read_expired(Token)
      assert {true, []} = capture_queries(fn -> UserAuth.valid_session?(bob_token, bob) end)
    end

    test "changing a user's password immediately evicts the cached user struct" do
      owner = user()
      token = owner.__metadata__.token

      cached = UserAuth.user_from_session(%{"user_token" => token})
      assert cached.hashed_password == owner.hashed_password

      updated =
        Accounts.change_user_password!(
          owner,
          %{
            current_password: "valid-password",
            password: "new-password",
            password_confirmation: "new-password"
          },
          actor: owner
        )

      reloaded = UserAuth.user_from_session(%{"user_token" => token})
      assert reloaded.hashed_password == updated.hashed_password
      refute reloaded.hashed_password == owner.hashed_password
    end
  end

  describe "page load query efficiency" do
    setup do
      viewer = user()
      owner = user()

      Accounts.create_settings!(%{timezone: "America/Bogota", target_weight_kg: 72},
        actor: viewer
      )

      Accounts.create_settings!(%{timezone: "America/Bogota", target_weight_kg: 70}, actor: owner)
      Accounts.update_user_avatar!(viewer, upload(), actor: viewer)
      Accounts.update_user_avatar!(owner, upload(), actor: owner)
      Accounts.follow_user!(owner.id, actor: viewer)
      Food.create_food_photo!(upload(), actor: owner)
      SessionCache.clear()
      %{viewer: viewer, owner: owner}
    end

    test "GET + LiveView /app avoids duplicate auth and dead-render feed queries", %{
      conn: conn,
      viewer: viewer
    } do
      {{:ok, _view, _html}, cold_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app") end)

      assert length(cold_queries) <= 9
      assert count_matching(cold_queries, ~s(FROM "tokens")) == 1

      {{:ok, _view, _html}, warm_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app") end)

      assert length(warm_queries) <= 7
      assert count_matching(warm_queries, ~s(FROM "tokens")) == 0
    end

    test "GET + LiveView /app/account/settings loads avatar once and skips dead-render profile queries",
         %{conn: conn, viewer: viewer} do
      {{:ok, _view, _html}, cold_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app/account/settings") end)

      assert length(cold_queries) <= 6
      assert count_matching(cold_queries, ~s(FROM "tokens")) == 1
      assert count_matching(cold_queries, ~s(FROM "user_attachments")) == 1

      {{:ok, _view, _html}, warm_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app/account/settings") end)

      assert length(warm_queries) <= 4
      assert count_matching(warm_queries, ~s(FROM "tokens")) == 0
      assert count_matching(warm_queries, ~s(FROM "user_attachments")) == 1
    end

    test "GET + LiveView /app/profile/:nickname skips dead-render photos/nutrition and follow/unfollow skips avatar reload",
         %{conn: conn, viewer: viewer, owner: owner} do
      {{:ok, view, _html}, cold_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app/profile/#{owner.nickname}") end)

      assert length(cold_queries) <= 12
      assert count_matching(cold_queries, ~s(FROM "tokens")) == 1
      assert count_matching(cold_queries, ~s(FROM "food_photos")) == 3

      {{:ok, _warm_view, _html}, warm_queries} =
        capture_queries(fn -> live(log_in(conn, viewer), "/app/profile/#{owner.nickname}") end)

      assert length(warm_queries) <= 10
      assert count_matching(warm_queries, ~s(FROM "tokens")) == 0

      {{:ok, _anon_view, _html}, anon_queries} =
        capture_queries(fn -> live(conn, "/app/profile/#{owner.nickname}") end)

      assert length(anon_queries) <= 9

      avatar_before = avatar_src(view)
      assert is_binary(avatar_before)

      {_, unfollow_queries} = capture_queries(fn -> render_click(view, "unfollow") end)
      assert length(unfollow_queries) <= 6
      assert count_matching(unfollow_queries, ~s(FROM "tokens")) == 0
      assert count_matching(unfollow_queries, ~s(FROM "user_attachments")) == 0
      assert count_matching(unfollow_queries, ~s(FROM "blobs")) == 0
      assert has_element?(view, "#profile-followers dd", "0")
      assert avatar_src(view) == avatar_before

      {_, follow_queries} = capture_queries(fn -> render_click(view, "follow") end)
      assert length(follow_queries) <= 4
      assert count_matching(follow_queries, ~s(FROM "tokens")) == 0
      assert count_matching(follow_queries, ~s(FROM "user_attachments")) == 0
      assert count_matching(follow_queries, ~s(FROM "blobs")) == 0
      assert has_element?(view, "#profile-followers dd", "1")
      assert avatar_src(view) == avatar_before
    end
  end

  defp capture_queries(fun) do
    ref = make_ref()
    handler = {__MODULE__, ref}

    :ok =
      :telemetry.attach(
        handler,
        [:open_track, :repo, :query],
        &__MODULE__.record_query/4,
        {self(), ref}
      )

    try do
      result = fun.()
      {result, drain_queries(ref, [])}
    after
      :telemetry.detach(handler)
    end
  end

  @doc false
  def record_query(_event, _measurements, metadata, {pid, ref}) do
    send(pid, {ref, metadata.query})
  end

  defp drain_queries(ref, acc) do
    receive do
      {^ref, query} -> drain_queries(ref, [query | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end

  defp count_matching(queries, fragment) do
    Enum.count(queries, &String.contains?(&1, fragment))
  end

  defp avatar_src(view) do
    view
    |> render()
    |> LazyHTML.from_fragment()
    |> LazyHTML.query("#profile-avatar")
    |> LazyHTML.attribute("src")
    |> List.first()
  end
end
