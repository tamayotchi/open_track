defmodule OpenTrack.Storage.S3Service do
  @moduledoc """
  S3/R2 storage service extending `AshStorage.Service.S3` with cacheable
  presigned URLs and immutable private `Cache-Control` object metadata.

  `AshStorage.Service.S3.url/2` signs every call with `DateTime.utc_now()`,
  causing disconnected HTML renders, LiveView connected mounts, and reloads to
  produce different query signatures for the same object. This service quantizes
  presigned URL timestamps down to a fixed UTC bucket window (`:url_cache_window`,
  default 300s) and ensures `expires >= window * 2` (default 600s), keeping each
  URL byte-for-byte identical within a bucket while always remaining valid for at
  least one full bucket window.

  Uploaded objects are tagged with `Cache-Control: private, max-age=31536000, immutable`
  because blob keys are immutable random identifiers and access is bounded by the
  private presigned URL lifetime.
  """

  @behaviour AshStorage.Service

  alias AshStorage.Service.Context
  alias AshStorage.Service.S3

  @default_access_key_id_env "AWS_ACCESS_KEY_ID"
  @default_secret_access_key_env "AWS_SECRET_ACCESS_KEY"
  @default_cache_control "private, max-age=31536000, immutable"
  @default_expires_in 300
  @default_url_cache_window 300

  @impl true
  defdelegate service_opts_fields, to: S3

  @impl true
  defdelegate download(key, ctx), to: S3

  @impl true
  defdelegate delete(key, ctx), to: S3

  @impl true
  defdelegate exists?(key, ctx), to: S3

  @impl true
  defdelegate head(key, ctx), to: S3

  @impl true
  defdelegate direct_upload(key, ctx), to: S3

  @impl true
  def upload(key, data, %Context{} = ctx) do
    full_key = prefixed_key(key, ctx)
    headers = upload_headers(ctx, data)

    case req(ctx) do
      {:ok, request} ->
        request
        |> Req.put(url: "/#{full_key}", body: data, headers: headers)
        |> handle_upload_response()

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def url(key, %Context{} = ctx) do
    opts = ctx.service_opts

    if Keyword.get(opts, :presigned, false) do
      presigned_url(key, ctx, opts)
    else
      S3.url(key, ctx)
    end
  end

  defp presigned_url(key, ctx, opts) do
    case resolve_credentials(opts) do
      {:ok, {access_key_id, secret_access_key}} ->
        window = resolve_cache_window(opts)
        now = resolve_now(opts)
        bucket_dt = bucket_datetime(now, window)
        expires = max(opts[:expires_in] || @default_expires_in, window * 2)

        presign_opts =
          [
            bucket: Keyword.fetch!(opts, :bucket),
            key: prefixed_key(key, ctx),
            region: Keyword.get(opts, :region, "us-east-1"),
            access_key_id: access_key_id,
            secret_access_key: secret_access_key,
            datetime: bucket_dt,
            expires: expires
          ]
          |> maybe_put(:endpoint_url, Keyword.get(opts, :endpoint_url))

        ReqS3.presign_url(presign_opts)

      {:error, reason} ->
        raise ArgumentError, "could not generate S3 presigned URL: #{inspect(reason)}"
    end
  end

  defp resolve_cache_window(opts) do
    case Keyword.get(opts, :url_cache_window, @default_url_cache_window) do
      nil ->
        @default_url_cache_window

      window when is_integer(window) and window > 0 ->
        window

      invalid ->
        raise ArgumentError,
              "expected :url_cache_window to be a positive integer, got: #{inspect(invalid)}"
    end
  end

  defp resolve_now(opts) do
    case Keyword.get(opts, :now) do
      %DateTime{} = dt -> dt
      fun when is_function(fun, 0) -> fun.()
      nil -> DateTime.utc_now()
    end
  end

  defp bucket_datetime(%DateTime{} = now, window) do
    now
    |> DateTime.to_unix()
    |> Integer.floor_div(window)
    |> Kernel.*(window)
    |> DateTime.from_unix!()
  end

  defp req(%Context{service_opts: opts}) do
    case resolve_credentials(opts) do
      {:ok, {access_key_id, secret_access_key}} ->
        bucket = Keyword.fetch!(opts, :bucket)
        endpoint = endpoint_url(opts)

        sigv4_opts = [
          service: :s3,
          region: Keyword.get(opts, :region, "us-east-1"),
          access_key_id: access_key_id,
          secret_access_key: secret_access_key
        ]

        tls_versions = parse_tls_versions(opts)

        req_opts =
          [
            base_url: "#{endpoint}/#{bucket}",
            aws_sigv4: sigv4_opts,
            retry: :transient,
            connect_options: [transport_opts: [versions: tls_versions]]
          ]
          |> maybe_put(:plug, Keyword.get(opts, :plug))

        {:ok, Req.new(req_opts)}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp parse_tls_versions(opts) do
    opts
    |> Keyword.get(:tls_versions, "tlsv1.2")
    |> String.split(",")
    |> Enum.map(&String.trim/1)
    |> Enum.filter(&(&1 in ["tlsv1.2", "tlsv1.3"]))
    |> Enum.map(&String.to_atom/1)
  end

  defp handle_upload_response({:ok, %{status: status}}) when status in 200..299, do: :ok
  defp handle_upload_response({:ok, %{status: status, body: body}}), do: {:error, {status, body}}
  defp handle_upload_response({:error, reason}), do: {:error, reason}

  defp upload_headers(%Context{} = ctx, data) do
    cache_control = Keyword.get(ctx.service_opts, :cache_control, @default_cache_control)

    []
    |> maybe_put_header("cache-control", cache_control)
    |> maybe_put_content_md5(ctx, data)
    |> maybe_put_header("content-type", ctx.content_type)
  end

  defp maybe_put_content_md5(headers, %{expected_md5: md5}, data)
       when is_binary(md5) and (is_binary(data) or is_list(data)) do
    [{"content-md5", md5} | headers]
  end

  defp maybe_put_content_md5(headers, _ctx, _data), do: headers

  defp maybe_put_header(headers, name, value) when is_binary(value) and value != "" do
    [{name, value} | headers]
  end

  defp maybe_put_header(headers, _name, _value), do: headers

  defp endpoint_url(opts) do
    Keyword.get(opts, :endpoint_url) ||
      "https://s3.#{Keyword.get(opts, :region, "us-east-1")}.amazonaws.com"
  end

  defp prefixed_key(key, %Context{service_opts: opts}) do
    case Keyword.get(opts, :prefix) do
      nil -> key
      "" -> key
      prefix -> "#{prefix}#{key}"
    end
  end

  defp resolve_credentials(opts) do
    with {:ok, access_key_id} <-
           resolve_credential(
             opts,
             :access_key_id,
             :access_key_id_env,
             @default_access_key_id_env
           ),
         {:ok, secret_access_key} <-
           resolve_credential(
             opts,
             :secret_access_key,
             :secret_access_key_env,
             @default_secret_access_key_env
           ) do
      {:ok, {access_key_id, secret_access_key}}
    end
  end

  defp resolve_credential(opts, key, env_key, default_env) do
    case Keyword.get(opts, key) || System.get_env(Keyword.get(opts, env_key) || default_env) do
      nil -> {:error, :missing_credentials}
      "" -> {:error, :missing_credentials}
      value -> {:ok, value}
    end
  end

  defp maybe_put(keyword, _key, nil), do: keyword
  defp maybe_put(keyword, key, value), do: Keyword.put(keyword, key, value)
end
