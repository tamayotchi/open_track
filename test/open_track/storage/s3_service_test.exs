defmodule OpenTrack.Storage.S3ServiceTest do
  use ExUnit.Case, async: false

  alias AshStorage.Service.Context
  alias AshStorage.Service.S3
  alias OpenTrack.Storage.S3Service

  @base_opts [
    bucket: "tama-track",
    prefix: "food/",
    endpoint_url: "https://acct123.r2.cloudflarestorage.com",
    region: "auto",
    access_key_id: "AKIA_TEST_KEY",
    secret_access_key: "SECRET_TEST_KEY",
    presigned: true,
    expires_in: 600,
    url_cache_window: 300
  ]

  defp parse_query(url) do
    url
    |> URI.parse()
    |> Map.fetch!(:query)
    |> URI.decode_query()
  end

  defp parse_amz_date(basic_iso) do
    <<y::binary-size(4), m::binary-size(2), d::binary-size(2), "T", hh::binary-size(2),
      mm::binary-size(2), ss::binary-size(2), "Z">> = basic_iso

    {:ok, dt, 0} = DateTime.from_iso8601("#{y}-#{m}-#{d}T#{hh}:#{mm}:#{ss}Z")
    dt
  end

  describe "url/2 presigned URL bucketing" do
    test "produces byte-for-byte identical presigned URLs throughout the same 5-minute bucket" do
      key = "abc123def456"

      urls =
        for now <- [
              ~U[2026-04-01 12:00:00Z],
              ~U[2026-04-01 12:02:17Z],
              ~U[2026-04-01 12:04:59Z],
              fn -> ~U[2026-04-01 12:03:45Z] end
            ] do
          ctx = Context.new(Keyword.put(@base_opts, :now, now))
          S3Service.url(key, ctx)
        end

      [first | rest] = urls
      assert Enum.all?(rest, &(&1 == first))

      uri = URI.parse(first)
      assert uri.scheme == "https"
      assert uri.host == "acct123.r2.cloudflarestorage.com"
      assert uri.path == "/tama-track/food/abc123def456"

      query = parse_query(first)
      assert query["X-Amz-Date"] == "20260401T120000Z"
      assert query["X-Amz-Expires"] == "600"
      assert is_binary(query["X-Amz-Signature"]) and query["X-Amz-Signature"] != ""
    end

    test "rotates to a new timestamp in the next bucket while always keeping at least url_cache_window validity" do
      key = "photo-key-1"
      window = 300

      end_of_bucket_1 = ~U[2026-04-01 12:04:59Z]
      start_of_bucket_2 = ~U[2026-04-01 12:05:00Z]
      end_of_bucket_2 = ~U[2026-04-01 12:09:59Z]

      url_1 = S3Service.url(key, Context.new(Keyword.put(@base_opts, :now, end_of_bucket_1)))
      url_2 = S3Service.url(key, Context.new(Keyword.put(@base_opts, :now, start_of_bucket_2)))
      url_2_end = S3Service.url(key, Context.new(Keyword.put(@base_opts, :now, end_of_bucket_2)))

      refute url_1 == url_2
      assert url_2 == url_2_end

      query_1 = parse_query(url_1)
      query_2 = parse_query(url_2)

      assert query_1["X-Amz-Date"] == "20260401T120000Z"
      assert query_2["X-Amz-Date"] == "20260401T120500Z"
      refute query_1["X-Amz-Signature"] == query_2["X-Amz-Signature"]

      for {now, url} <- [
            {end_of_bucket_1, url_1},
            {start_of_bucket_2, url_2},
            {end_of_bucket_2, url_2_end}
          ] do
        query = parse_query(url)
        signed_at = parse_amz_date(query["X-Amz-Date"])
        expires = String.to_integer(query["X-Amz-Expires"])
        remaining = DateTime.to_unix(signed_at) + expires - DateTime.to_unix(now)
        assert remaining >= window
      end
    end

    test "enforces expires >= url_cache_window * 2 and respects larger expires_in values" do
      now = ~U[2026-04-01 12:04:59Z]

      short_ctx =
        Context.new(
          @base_opts
          |> Keyword.put(:expires_in, 120)
          |> Keyword.put(:url_cache_window, 300)
          |> Keyword.put(:now, now)
        )

      short_query = "k" |> S3Service.url(short_ctx) |> parse_query()
      assert short_query["X-Amz-Expires"] == "600"

      long_ctx =
        Context.new(
          @base_opts
          |> Keyword.put(:expires_in, 900)
          |> Keyword.put(:url_cache_window, 300)
          |> Keyword.put(:now, now)
        )

      long_query = "k" |> S3Service.url(long_ctx) |> parse_query()
      assert long_query["X-Amz-Expires"] == "900"
    end

    test "raises ArgumentError when url_cache_window is not a positive integer" do
      ctx = Context.new(Keyword.put(@base_opts, :url_cache_window, 0))

      assert_raise ArgumentError, ~r/url_cache_window/, fn ->
        S3Service.url("k", ctx)
      end
    end
  end

  describe "url/2 non-presigned and credential parity with AshStorage.Service.S3" do
    test "non-presigned URLs match AshStorage.Service.S3.url/2" do
      for opts <- [
            [
              bucket: "tama-track",
              prefix: "avatars/",
              endpoint_url: "https://r2.example.com",
              presigned: false
            ],
            [bucket: "tama-track", region: "us-east-1", presigned: false],
            [bucket: "tama-track", prefix: "food/"]
          ] do
        ctx = Context.new(opts)
        assert S3Service.url("item-1", ctx) == S3.url("item-1", ctx)
      end
    end

    test "resolves env-backed credentials and matches AshStorage.Service.S3 error on missing credentials" do
      id_env = "OPEN_TRACK_TEST_S3_KEY_ID"
      secret_env = "OPEN_TRACK_TEST_S3_SECRET"

      on_exit(fn ->
        System.delete_env(id_env)
        System.delete_env(secret_env)
      end)

      env_opts = [
        bucket: "tama-track",
        prefix: "food/",
        endpoint_url: "https://acct123.r2.cloudflarestorage.com",
        region: "auto",
        access_key_id_env: id_env,
        secret_access_key_env: secret_env,
        presigned: true,
        now: ~U[2026-04-01 12:01:00Z]
      ]

      System.delete_env(id_env)
      System.delete_env(secret_env)

      s3_error =
        assert_raise ArgumentError, fn ->
          S3.url("missing-creds", Context.new(env_opts))
        end

      service_error =
        assert_raise ArgumentError, fn ->
          S3Service.url("missing-creds", Context.new(env_opts))
        end

      assert service_error.message == s3_error.message

      System.put_env(id_env, "ENV_ACCESS_KEY")
      System.put_env(secret_env, "ENV_SECRET_KEY")

      url = S3Service.url("with-creds", Context.new(env_opts))
      query = parse_query(url)

      assert String.starts_with?(
               query["X-Amz-Credential"],
               "ENV_ACCESS_KEY/20260401/auto/s3/aws4_request"
             )
    end
  end

  describe "service_opts_fields/0 compatibility" do
    test "matches AshStorage.Service.S3 and casts persisted blob options cleanly" do
      assert S3Service.service_opts_fields() == S3.service_opts_fields()
      refute Keyword.has_key?(S3Service.service_opts_fields(), :access_key_id)
      refute Keyword.has_key?(S3Service.service_opts_fields(), :secret_access_key)

      stored_opts = %{
        "bucket" => "tama-track",
        "prefix" => "food/",
        "endpoint_url" => "https://acct123.r2.cloudflarestorage.com",
        "region" => "auto",
        "access_key_id_env" => "R2_ACCESS_KEY_ID",
        "secret_access_key_env" => "R2_SECRET_ACCESS_KEY"
      }

      assert {:ok, parsed} =
               Ash.Type.cast_stored(Ash.Type.Keyword, stored_opts,
                 fields: S3Service.service_opts_fields()
               )

      assert parsed[:bucket] == "tama-track"
      assert parsed[:prefix] == "food/"
      assert parsed[:region] == "auto"
    end
  end

  describe "upload/3" do
    test "sends immutable private Cache-Control, Content-Type, and Content-MD5 headers" do
      test_pid = self()
      payload = "compressed-webp-bytes"
      md5 = payload |> :erlang.md5() |> Base.encode64()

      plug = fn conn ->
        {:ok, body, conn} = Plug.Conn.read_body(conn)

        send(test_pid, {
          :uploaded,
          conn.method,
          conn.request_path,
          Map.new(conn.req_headers),
          body
        })

        Plug.Conn.send_resp(conn, 200, "")
      end

      ctx =
        @base_opts
        |> Keyword.put(:plug, plug)
        |> Context.new(content_type: "image/webp")
        |> Context.put_expected_md5(md5)

      assert :ok == S3Service.upload("photo-uuid", payload, ctx)

      assert_receive {:uploaded, "PUT", "/tama-track/food/photo-uuid", headers, ^payload}
      assert headers["cache-control"] == "private, max-age=31536000, immutable"
      assert headers["content-type"] == "image/webp"
      assert headers["content-md5"] == md5
      assert String.starts_with?(headers["authorization"], "AWS4-HMAC-SHA256 ")
    end

    test "returns error tuples on HTTP failure or missing credentials" do
      plug = fn conn ->
        Plug.Conn.send_resp(conn, 403, "AccessDenied")
      end

      ctx = Context.new(Keyword.put(@base_opts, :plug, plug))
      assert {:error, {403, "AccessDenied"}} == S3Service.upload("photo-uuid", "bytes", ctx)

      missing_creds_ctx =
        Context.new(
          bucket: "tama-track",
          access_key_id_env: "OPEN_TRACK_UNSET_KEY",
          secret_access_key_env: "OPEN_TRACK_UNSET_SECRET"
        )

      assert {:error, :missing_credentials} ==
               S3Service.upload("photo-uuid", "bytes", missing_creds_ctx)
    end
  end
end
