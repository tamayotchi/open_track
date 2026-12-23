defmodule OpenTrack.Storage.Changes.AttachFileOutsideTransaction do
  @moduledoc """
  Attaches a `:file` argument to a resource without holding a SQLite write
  transaction open during storage network I/O.

  Lifecycle:

  1. `before_transaction` — runs only after input validation and authorization
     pass, reads the file bytes, computes the MD5 checksum and size, and uploads
     the object to the configured `AshStorage` service outside any DB
     transaction.
  2. `after_action` — runs inside the short DB transaction to create the
     `Blob`, destroy any replaced `has_one_attached` attachment/blob rows, and
     create the new attachment row.
  3. `after_transaction` — runs outside the DB transaction:
     - on `{:ok, record}`, deletes any replaced old storage objects;
     - on `{:error, _}` (including rolled-back transactions and raised
       exceptions), deletes the newly uploaded object so no orphaned bytes
       remain.

  ## Options

  - `:argument` - (required) the name of the `:file` argument on the action
  - `:attachment` - (required) the name of the `AshStorage` attachment
  """

  use Ash.Resource.Change

  require Ash.Query
  require Logger

  alias Ash.Changeset
  alias Ash.Resource
  alias Ash.Scope
  alias Ash.Type.File, as: AshFile
  alias AshStorage.Info
  alias AshStorage.Service.Context
  alias Spark.Dsl.Extension

  @upload_context_key :__open_track_storage_upload__
  @replaced_objects_key :__open_track_replaced_storage_objects__

  @impl true
  def init(opts) do
    with :ok <- validate_opt(opts, :argument),
         :ok <- validate_opt(opts, :attachment) do
      {:ok, opts}
    end
  end

  @impl true
  def atomic(_changeset, _opts, _context) do
    {:not_atomic, "file uploads must run outside database transactions"}
  end

  @impl true
  def change(changeset, opts, context) do
    argument = opts[:argument]
    attachment = opts[:attachment]
    context_opts = Scope.to_opts(context)

    changeset
    # Force bulk/ID-based updates through Ash's single-record `with_hooks` path
    # so `after_transaction` cleanup also runs if the transaction raises.
    |> Changeset.around_transaction(fn cs, callback -> callback.(cs) end)
    |> Changeset.before_transaction(fn cs ->
      if cs.valid? do
        upload_before_transaction(cs, argument, attachment)
      else
        cs
      end
    end)
    |> Changeset.after_action(fn cs, record ->
      case cs.context[@upload_context_key] do
        nil ->
          {:ok, record}

        upload_info ->
          persist_attachment(cs, record, upload_info, context_opts)
      end
    end)
    |> Changeset.after_transaction(fn cs, result ->
      handle_after_transaction(cs, result)
    end)
  end

  defp validate_opt(opts, key) do
    if opts[key], do: :ok, else: {:error, "#{key} is required"}
  end

  defp upload_before_transaction(changeset, argument, attachment_name) do
    case Changeset.get_argument(changeset, argument) do
      nil ->
        changeset

      %AshFile{} = file ->
        do_upload(changeset, attachment_name, file)
    end
  end

  defp do_upload(changeset, attachment_name, file) do
    resource = changeset.resource

    with {:ok, attachment_def} <- fetch_attachment(resource, attachment_name),
         {:ok, {service_mod, service_opts}} <- resolve_service(resource, attachment_def) do
      data = read_file(file)
      {filename, content_type} = extract_file_metadata(file)
      checksum = :crypto.hash(:md5, data) |> Base.encode64()
      byte_size = byte_size(data)

      base_ctx =
        Context.new(service_opts,
          resource: resource,
          attachment: attachment_def,
          actor: changeset.context[:private][:actor],
          tenant: changeset.tenant
        )

      key = AshStorage.resolve_key(attachment_def, base_ctx, changeset)

      upload_ctx =
        base_ctx
        |> Context.put_expected_md5(checksum)
        |> Context.put_blob_metadata(content_type: content_type, filename: filename)

      case normalize_upload(service_mod.upload(key, data, upload_ctx)) do
        {:ok, extra_blob_attrs} ->
          blob_attrs =
            %{
              key: key,
              filename: filename,
              content_type: content_type,
              byte_size: byte_size,
              checksum: checksum,
              service_name: service_mod,
              service_opts: persistable_service_opts(service_mod, service_opts),
              metadata: %{}
            }
            |> Map.merge(extra_blob_attrs)

          Changeset.put_context(changeset, @upload_context_key, %{
            attachment_def: attachment_def,
            blob_attrs: blob_attrs,
            key: key,
            service_mod: service_mod,
            ctx: base_ctx
          })

        {:error, error} ->
          Changeset.add_error(changeset, error)
      end
    else
      {:error, error} ->
        Changeset.add_error(changeset, error)
    end
  end

  defp persist_attachment(changeset, record, upload_info, context_opts) do
    action_opts = Keyword.put(context_opts, :tenant, changeset.tenant)
    resource = record.__struct__
    blob_resource = Info.storage_blob_resource!(resource)

    with {:ok, blob} <-
           Ash.create(
             blob_resource,
             upload_info.blob_attrs,
             Keyword.merge(action_opts, action: :create)
           ),
         {:ok, replaced_objects} <-
           maybe_replace_existing(record, upload_info, action_opts),
         {:ok, attachment} <-
           create_attachment(record, upload_info.attachment_def, blob, action_opts) do
      record =
        record
        |> Resource.put_metadata(:blob, blob)
        |> Resource.put_metadata(:attachment, attachment)
        |> Resource.put_metadata(@replaced_objects_key, replaced_objects)

      {:ok, record}
    end
  end

  defp handle_after_transaction(_changeset, {:ok, record}) do
    replaced_objects = record.__metadata__[@replaced_objects_key] || []

    Enum.each(replaced_objects, fn {service_mod, ctx, key} ->
      delete_object_safely(service_mod, ctx, key)
    end)

    cleaned_record = %{
      record
      | __metadata__: Map.delete(record.__metadata__, @replaced_objects_key)
    }

    {:ok, cleaned_record}
  end

  defp handle_after_transaction(changeset, {:error, error}) do
    case changeset.context[@upload_context_key] do
      %{service_mod: service_mod, ctx: ctx, key: key} ->
        delete_object_safely(service_mod, ctx, key)

      nil ->
        :ok
    end

    {:error, error}
  end

  defp maybe_replace_existing(record, %{attachment_def: %{type: :one}} = upload_info, action_opts) do
    case find_attachments(record, upload_info.attachment_def, action_opts) do
      {:ok, []} ->
        {:ok, []}

      {:ok, existing} ->
        destroy_existing_records(existing, record.__struct__, upload_info, action_opts)

      {:error, _} = error ->
        error
    end
  end

  defp maybe_replace_existing(_record, %{attachment_def: %{type: :many}}, _action_opts),
    do: {:ok, []}

  defp destroy_existing_records(attachments, resource, upload_info, action_opts) do
    destroy_opts = Keyword.merge(action_opts, action: :destroy, return_destroyed?: true)

    Enum.reduce_while(attachments, {:ok, []}, fn att, {:ok, objects_acc} ->
      blob = att.blob
      old_object = build_old_object(blob, resource, upload_info, action_opts)

      with {:ok, _} <- Ash.destroy(att, destroy_opts),
           {:ok, _} <- Ash.destroy(blob, destroy_opts) do
        {:cont, {:ok, [old_object | objects_acc]}}
      else
        {:error, error} -> {:halt, {:error, error}}
      end
    end)
  end

  defp build_old_object(blob, resource, upload_info, action_opts) do
    service_mod = blob.service_name
    persisted_opts = blob.parsed_service_opts || []

    service_opts =
      if service_mod == upload_info.service_mod do
        Keyword.merge(upload_info.ctx.service_opts, persisted_opts)
      else
        persisted_opts
      end

    ctx =
      Context.new(service_opts,
        resource: resource,
        attachment: upload_info.attachment_def,
        actor: Keyword.get(action_opts, :actor),
        tenant: Keyword.get(action_opts, :tenant)
      )

    {service_mod, ctx, blob.key}
  end

  defp find_attachments(record, attachment_def, action_opts) do
    resource = record.__struct__
    attachment_resource = Info.storage_attachment_resource!(resource)
    filter = attachment_parent_filter(resource, attachment_resource, attachment_def, record)
    read_opts = Keyword.take(action_opts, [:actor, :tenant, :authorize?, :tracer])

    attachment_resource
    |> Ash.Query.filter(^filter)
    |> Ash.Query.load(blob: :parsed_service_opts)
    |> Ash.read(read_opts)
  end

  defp create_attachment(record, attachment_def, blob, action_opts) do
    resource = record.__struct__
    attachment_resource = Info.storage_attachment_resource!(resource)

    params =
      resource
      |> attachment_parent_filter(attachment_resource, attachment_def, record)
      |> Map.new()
      |> Map.put(:blob_id, blob.id)

    Ash.create(attachment_resource, params, Keyword.merge(action_opts, action: :create))
  end

  defp attachment_parent_filter(resource, attachment_resource, attachment_def, record) do
    record_id = record |> Map.get(:id) |> to_string()

    parent_rel =
      attachment_resource
      |> Extension.get_entities([:attachment])
      |> Enum.find(&(&1.resource == resource))

    if parent_rel do
      [{:name, to_string(attachment_def.name)}, {:"#{parent_rel.name}_id", record_id}]
    else
      [
        name: to_string(attachment_def.name),
        record_type: to_string(resource),
        record_id: record_id
      ]
    end
  end

  defp fetch_attachment(resource, attachment_name) do
    case Info.attachment(resource, attachment_name) do
      {:ok, attachment_def} ->
        {:ok, attachment_def}

      :error ->
        {:error,
         "Attachment #{inspect(attachment_name)} is not configured on #{inspect(resource)}"}
    end
  end

  defp resolve_service(resource, attachment_def) do
    case Info.service_for_attachment(resource, attachment_def) do
      {:ok, service} -> {:ok, service}
      :error -> {:error, :no_service_configured}
    end
  end

  defp normalize_upload(:ok), do: {:ok, %{}}
  defp normalize_upload({:ok, attrs}) when is_map(attrs), do: {:ok, attrs}
  defp normalize_upload({:error, _} = error), do: error

  defp persistable_service_opts(service_mod, service_opts) do
    if Code.ensure_loaded?(service_mod) and
         function_exported?(service_mod, :service_opts_fields, 0) do
      field_names = service_mod.service_opts_fields() |> Keyword.keys()

      service_opts
      |> Keyword.take(field_names)
      |> Map.new()
    else
      %{}
    end
  end

  defp read_file(%AshFile{} = file) do
    {:ok, device} = AshFile.open(file, [:read, :binary])
    read_and_close(device)
  end

  defp read_and_close(device) do
    case IO.binread(device, :eof) do
      :eof -> <<>>
      data when is_binary(data) -> data
      {:error, reason} -> raise "could not read uploaded file: #{inspect(reason)}"
    end
  after
    File.close(device)
  end

  defp extract_file_metadata(%AshFile{} = file) do
    {file_filename(file), file_content_type(file)}
  end

  defp file_filename(%AshFile{} = file) do
    case AshFile.filename(file) do
      {:ok, name} when is_binary(name) and name != "" -> name
      _ -> "upload"
    end
  end

  defp file_content_type(%AshFile{} = file) do
    case AshFile.content_type(file) do
      {:ok, type} when is_binary(type) and type != "" -> type
      _ -> "application/octet-stream"
    end
  end

  defp delete_object_safely(service_mod, ctx, key) do
    case service_mod.delete(key, ctx) do
      :ok ->
        :ok

      {:error, reason} ->
        Logger.warning(
          "Failed to delete storage object #{inspect(key)} via #{inspect(service_mod)}: #{inspect(reason)}"
        )

        :ok
    end
  rescue
    exception ->
      Logger.warning(
        "Raised while deleting storage object #{inspect(key)} via #{inspect(service_mod)}: #{Exception.message(exception)}"
      )

      :ok
  end
end
