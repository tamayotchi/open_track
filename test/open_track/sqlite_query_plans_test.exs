defmodule OpenTrack.SqliteQueryPlansTest do
  use OpenTrack.DataCase

  import OpenTrack.AnalysisFixtures
  import OpenTrack.Fixtures

  alias Ecto.Adapters.SQL
  alias OpenTrack.Accounts
  alias OpenTrack.Accounts.Token
  alias OpenTrack.Food

  @auth_opts [context: %{private: %{ash_authentication?: true}}]

  setup do
    configure_ai()
    stub_prediction()

    viewer = user(%{nickname: "plan_viewer", email: "plan-viewer@example.com"})
    creator = user(%{nickname: "plan_creator", email: "plan-creator@example.com"})
    Accounts.create_settings!(%{target_weight_kg: 72.0, timezone: "Etc/UTC"}, actor: viewer)
    Accounts.create_settings!(%{target_weight_kg: 68.0, timezone: "Etc/UTC"}, actor: creator)
    Accounts.follow_user!(creator.id, actor: viewer)
    photo = create_analyzed_photo(creator)
    create_unanalyzed_photo(creator)

    %{viewer: viewer, creator: creator, photo: photo}
  end

  test "get_public_profile! uses NOCASE index and covering scalar subqueries without scans", %{
    creator: creator
  } do
    {profile, [{_sql, details}]} =
      explain_queries(fn ->
        Accounts.get_public_profile!("PLAN_CREATOR",
          load: [:followers_count, :following_count]
        )
      end)

    assert profile.id == creator.id
    assert {profile.followers_count, profile.following_count} == {1, 0}
    assert_indexed_plan(details)
    assert Enum.any?(details, &(&1 =~ "SEARCH u0 USING INDEX users_nickname_nocase_idx"))
    assert Enum.any?(details, &(&1 =~ "SEARCH s1 USING INDEX settings_unique_user_index"))

    assert Enum.any?(
             details,
             &(&1 =~
                 "SEARCH follows USING COVERING INDEX follows_followed_id_index (followed_id=?)")
           )

    assert Enum.any?(
             details,
             &(&1 =~
                 "SEARCH follows USING COVERING INDEX follows_unique_follow_index (follower_id=?)")
           )
  end

  test "get_user_by_id! and loading settings use CAST(id/user_id AS TEXT) indexes", %{
    viewer: viewer
  } do
    {loaded, [{_id_sql, id_details}]} =
      explain_queries(fn ->
        Accounts.get_user_by_id!(viewer.id, actor: viewer)
      end)

    assert loaded.id == viewer.id
    assert_indexed_plan(id_details)
    assert Enum.any?(id_details, &(&1 =~ "SEARCH u0 USING INDEX users_cast_id_idx"))

    {with_settings, [{_user_sql, user_details}, {_settings_sql, settings_details}]} =
      explain_queries(fn ->
        Accounts.get_user_by_id!(viewer.id,
          actor: viewer,
          load: [:settings, :followers_count, :following_count]
        )
      end)

    assert with_settings.settings.target_weight_kg == 72.0
    assert {with_settings.followers_count, with_settings.following_count} == {0, 1}
    assert_indexed_plan(user_details)
    assert Enum.any?(user_details, &(&1 =~ "SEARCH u0 USING INDEX users_cast_id_idx"))
    assert_indexed_plan(settings_details)
    assert Enum.any?(settings_details, &(&1 =~ "SEARCH s0 USING INDEX settings_cast_user_id_idx"))
  end

  test "get_user_by_email! uses NOCASE email index", %{viewer: viewer} do
    {loaded, [{_sql, details}]} =
      explain_queries(fn ->
        Accounts.get_user_by_email!("PLAN-VIEWER@EXAMPLE.COM", @auth_opts)
      end)

    assert loaded.id == viewer.id
    assert_indexed_plan(details)
    assert Enum.any?(details, &(&1 =~ "SEARCH u0 USING INDEX users_email_nocase_idx"))
  end

  test "get_follow! uses composite CAST follow index", %{viewer: viewer, creator: creator} do
    {follow, [{_sql, details}]} =
      explain_queries(fn ->
        Accounts.get_follow!(creator.id, actor: viewer)
      end)

    assert follow.followed_id == creator.id
    assert_indexed_plan(details)
    assert Enum.any?(details, &(&1 =~ "SEARCH f0 USING INDEX follows_cast_followed_follower_idx"))
  end

  test "list_food_photos! count and keyset pages use index order without temp B-trees", %{
    creator: creator
  } do
    {first_page, [{_count_sql, count_details}, {_page_sql, page_details}]} =
      explain_queries(fn ->
        Food.list_food_photos!(creator.id, page: [limit: 1, count: true])
      end)

    assert first_page.count == 2
    assert length(first_page.results) == 1
    assert_indexed_plan(count_details)
    assert_indexed_plan(page_details)

    assert Enum.any?(
             page_details,
             &(&1 =~ "SEARCH f0 USING INDEX food_photos_cast_user_inserted_id_idx")
           )

    refute Enum.any?(page_details, &(&1 =~ "USE TEMP B-TREE FOR ORDER BY"))

    keyset = List.last(first_page.results).__metadata__.keyset

    {second_page, [{_next_sql, next_details}]} =
      explain_queries(fn ->
        Food.list_food_photos!(creator.id, page: [limit: 1, after: keyset])
      end)

    assert length(second_page.results) == 1
    assert_indexed_plan(next_details)

    assert Enum.any?(
             next_details,
             &(&1 =~ "SEARCH f0 USING INDEX food_photos_cast_user_inserted_id_idx")
           )

    refute Enum.any?(next_details, &(&1 =~ "USE TEMP B-TREE FOR ORDER BY"))
  end

  test "get_food_photo! uses CAST(id AS TEXT) index for owners and workers", %{
    creator: creator,
    photo: photo
  } do
    for actor <- [creator, %{role: :food_analysis}] do
      {loaded, [{_sql, details}]} =
        explain_queries(fn ->
          Food.get_food_photo!(photo.id, actor: actor)
        end)

      assert loaded.id == photo.id
      assert_indexed_plan(details)
      assert Enum.any?(details, &(&1 =~ "SEARCH f0 USING INDEX food_photos_cast_id_idx"))
    end
  end

  test "nutrition_chart_data! uses composite CAST nutrition index", %{
    creator: creator,
    photo: photo
  } do
    from = DateTime.add(DateTime.utc_now(), -86_400)
    until = DateTime.add(DateTime.utc_now(), 86_400)

    {entries, [{_sql, details}]} =
      explain_queries(fn ->
        Food.nutrition_chart_data!(creator.id, from, until)
      end)

    assert Enum.map(entries, & &1.id) == [photo.id]
    assert_indexed_plan(details)
    assert Enum.any?(details, &(&1 =~ "SEARCH f0 USING INDEX food_photos_cast_nutrition_idx"))
  end

  test "list_followed_users_photos! uses covering CAST follow index for count and pages", %{
    viewer: viewer
  } do
    {page, [{_count_sql, count_details}, {_page_sql, page_details}]} =
      explain_queries(fn ->
        Food.list_followed_users_photos!(actor: viewer, page: [limit: 1, count: true])
      end)

    assert page.count == 2
    assert length(page.results) == 1

    for details <- [count_details, page_details] do
      assert_indexed_plan(details)

      assert Enum.any?(
               details,
               &(&1 =~ "SEARCH sf0 USING COVERING INDEX follows_cast_follower_followed_idx")
             )

      assert Enum.any?(
               details,
               &(&1 =~ "SEARCH f0 USING" and
                   &1 =~ "food_photos_user_id_inserted_at_index (user_id=?)")
             )
    end
  end

  test "expired token lookup uses CAST(expires_at AS TEXT) index" do
    {_tokens, [{_sql, details}]} =
      explain_queries(fn ->
        Token
        |> Ash.Query.for_read(:expired)
        |> Ash.read!(@auth_opts)
      end)

    assert_indexed_plan(details)
    assert Enum.any?(details, &(&1 =~ "SEARCH t0 USING INDEX tokens_cast_expires_at_idx"))
  end

  defp assert_indexed_plan(details) do
    assert Enum.any?(details, &(&1 =~ ~r/\bSEARCH\b/)),
           "expected SEARCH in query plan, got: #{inspect(details)}"

    refute Enum.any?(details, &(&1 =~ ~r/\bSCAN\b/)),
           "unexpected SCAN in query plan: #{inspect(details)}"

    refute Enum.any?(details, &(&1 =~ "MATERIALIZE")),
           "unexpected MATERIALIZE in query plan: #{inspect(details)}"
  end

  defp explain_queries(fun) do
    ref = make_ref()
    handler = {__MODULE__, ref}

    :ok =
      :telemetry.attach(
        handler,
        [:open_track, :repo, :query],
        &__MODULE__.record_query/4,
        {self(), ref}
      )

    {result, queries} =
      try do
        {fun.(), collect_queries(ref, [])}
      after
        :telemetry.detach(handler)
      end

    plans =
      Enum.map(queries, fn {sql, params} ->
        plan = SQL.query!(Repo, "EXPLAIN QUERY PLAN " <> sql, params)
        {sql, Enum.map(plan.rows, &List.last/1)}
      end)

    {result, plans}
  end

  def record_query(_event, _measurements, metadata, {pid, ref}) do
    send(pid, {ref, metadata.query, metadata.params})
  end

  defp collect_queries(ref, acc) do
    receive do
      {^ref, sql, params} -> collect_queries(ref, [{sql, params} | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
