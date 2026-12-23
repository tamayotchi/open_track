defmodule OpenTrack.Storage.AttachFileOutsideTransactionTest do
  use OpenTrack.DataCase
  use Oban.Testing, repo: OpenTrack.Repo

  import OpenTrack.Fixtures

  alias AshStorage.Service.Test, as: TestStorage
  alias OpenTrack.Accounts
  alias OpenTrack.Accounts.User
  alias OpenTrack.Food
  alias OpenTrack.Food.FoodPhoto
  alias OpenTrack.Food.FoodPhoto.AshOban.Worker.ProcessAnalysis, as: Worker
  alias OpenTrack.InstrumentedStorage
  alias OpenTrack.Storage.{Blob, UserAttachment}

  setup do
    previous_configs =
      for resource <- [FoodPhoto, User] do
        previous = Application.fetch_env!(:open_track, resource)

        Application.put_env(:open_track, resource, storage: [service: {InstrumentedStorage, []}])

        {resource, previous}
      end

    on_exit(fn ->
      InstrumentedStorage.reset()

      for {resource, previous} <- previous_configs do
        Application.put_env(:open_track, resource, previous)
      end
    end)

    %{owner: user()}
  end

  test "SQLite repo configures busy_timeout above the default Ecto query timeout" do
    assert Repo.config()[:busy_timeout] == 20_000
  end

  test "Food.create_food_photo uploads bytes outside any SQLite transaction with metadata", %{
    owner: owner
  } do
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?(), ctx})
        TestStorage.upload(key, bytes, ctx)
      end
    )

    photo = Food.create_food_photo!(upload(), actor: owner)

    assert_receive {:upload, key, false, ctx}
    assert ctx.content_type == "image/png"
    assert ctx.filename == "food.png"
    assert ctx.expected_md5 == :crypto.hash(:md5, image_bytes()) |> Base.encode64()

    loaded = Food.get_food_photo!(photo.id, actor: owner, load: [image: :blob])
    assert loaded.image.blob.key == key
    assert AshStorage.Operations.download(loaded.image.blob) == {:ok, image_bytes()}
    assert [_job] = all_enqueued(worker: Worker)
  end

  test "Accounts.update_user_avatar uploads and deletes replaced avatars outside transactions", %{
    owner: owner
  } do
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?()})
        TestStorage.upload(key, bytes, ctx)
      end,
      delete: fn key, ctx ->
        send(parent, {:delete, key, Repo.in_transaction?()})
        TestStorage.delete(key, ctx)
      end
    )

    Accounts.update_user_avatar!(owner, upload(), actor: owner)
    assert_receive {:upload, first_key, false}
    refute_receive {:delete, _, _}

    # Replace by record
    Accounts.update_user_avatar!(owner, upload(), actor: owner)
    assert_receive {:upload, second_key, false}
    assert_receive {:delete, ^first_key, false}
    assert TestStorage.list_keys() == [second_key]

    # Replace by ID (routes through Ash bulk/simple path)
    Accounts.update_user_avatar!(owner.id, upload(), actor: owner)
    assert_receive {:upload, third_key, false}
    assert_receive {:delete, ^second_key, false}
    assert TestStorage.list_keys() == [third_key]

    loaded = Accounts.get_user_by_id!(owner.id, actor: owner, load: [avatar: :blob])
    assert loaded.avatar.blob.key == third_key
    assert AshStorage.Operations.download(loaded.avatar.blob) == {:ok, image_bytes()}
  end

  test "unauthorized and invalid food photo or avatar requests never upload bytes", %{
    owner: owner
  } do
    parent = self()
    other = user()
    internal_actor = AshOban.Info.oban_trigger(FoodPhoto, :process_analysis).default_actor

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:unexpected_upload, key})
        TestStorage.upload(key, bytes, ctx)
      end
    )

    assert {:error, _} = Food.create_food_photo(upload())
    assert {:error, _} = Food.create_food_photo(upload(), actor: internal_actor)
    assert {:error, _} = Food.create_food_photo(upload(), %{user_id: owner.id}, actor: owner)

    assert {:error, _} =
             Food.create_food_photo(upload(), %{analysis_status: :completed}, actor: owner)

    assert {:error, _} = Food.create_food_photo(nil, actor: owner)
    assert {:error, _} = Food.create_food_photo(123, actor: owner)

    assert {:error, %Ash.Error.Forbidden{}} =
             Accounts.update_user_avatar(owner, upload(), actor: other)

    assert {:error, %Ash.Error.Forbidden{}} =
             Accounts.update_user_avatar(owner, upload(), actor: nil)

    assert {:error, _} = Accounts.update_user_avatar(owner.id, upload(), actor: other)

    assert {:error, _} =
             Accounts.update_user_avatar(owner, upload(), %{email: "x@example.com"}, actor: owner)

    assert {:error, _} = Accounts.update_user_avatar(owner, nil, actor: owner)
    assert {:error, _} = Accounts.update_user_avatar(owner, 123, actor: owner)

    refute_receive {:unexpected_upload, _}
    assert TestStorage.list_keys() == []
  end

  test "food photo DB transaction error cleans up uploaded bytes outside the transaction", %{
    owner: owner
  } do
    parent = self()
    existing = Food.create_food_photo!(upload(), actor: owner)

    existing_blob =
      Food.get_food_photo!(existing.id, actor: owner, load: [image: :blob]).image.blob

    # Force a clean {:error, _} unique-key collision on Blob inside the DB transaction.
    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?()})
        :ok = TestStorage.upload(key, bytes, ctx)
        {:ok, %{key: existing_blob.key}}
      end,
      delete: fn key, ctx ->
        send(parent, {:delete, key, Repo.in_transaction?()})
        TestStorage.delete(key, ctx)
      end
    )

    assert {:error, %Ash.Error.Invalid{}} = Food.create_food_photo(upload(), actor: owner)

    assert_receive {:upload, uploaded_key, false}
    assert_receive {:delete, ^uploaded_key, false}
    assert TestStorage.list_keys() == [existing_blob.key]
    assert length(Food.list_food_photos!(owner.id, page: [limit: 24]).results) == 1
    assert length(all_enqueued(worker: Worker)) == 1
  end

  test "attachment DB error during food photo creation rolls back photo and job and cleans up bytes",
       %{owner: owner} do
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?()})
        TestStorage.upload(key, bytes, ctx)
      end,
      delete: fn key, ctx ->
        send(parent, {:delete, key, Repo.in_transaction?()})
        TestStorage.delete(key, ctx)
      end
    )

    Repo.query!("DROP TABLE food_photo_attachments")

    assert {:error, %Ash.Error.Unknown{}} = Food.create_food_photo(upload(), actor: owner)

    assert_receive {:upload, uploaded_key, false}
    assert_receive {:delete, ^uploaded_key, false}
    assert Food.list_food_photos!(owner.id, page: [limit: 24]).results == []
    refute_enqueued(worker: Worker)
    assert TestStorage.list_keys() == []
  end

  test "raised DB exception during food photo creation rolls back and cleans up bytes outside transaction",
       %{owner: owner} do
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?()})
        TestStorage.upload(key, bytes, ctx)
      end,
      delete: fn key, ctx ->
        send(parent, {:delete, key, Repo.in_transaction?()})
        TestStorage.delete(key, ctx)
      end
    )

    Repo.query!("DROP TABLE oban_jobs")

    assert_raise Ash.Error.Unknown, fn -> Food.create_food_photo(upload(), actor: owner) end

    assert_receive {:upload, uploaded_key, false}
    assert_receive {:delete, ^uploaded_key, false}
    assert Food.list_food_photos!(owner.id, page: [limit: 24]).results == []
    assert TestStorage.list_keys() == []
  end

  test "DB error during avatar replacement rolls back, cleans up new bytes, and preserves old avatar",
       %{owner: owner} do
    Accounts.update_user_avatar!(owner, upload(), actor: owner)
    original = Accounts.get_user_by_id!(owner.id, actor: owner, load: [avatar: :blob])
    original_key = original.avatar.blob.key

    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        send(parent, {:upload, key, Repo.in_transaction?()})
        TestStorage.upload(key, bytes, ctx)
      end,
      delete: fn key, ctx ->
        send(parent, {:delete, key, Repo.in_transaction?()})
        TestStorage.delete(key, ctx)
      end
    )

    Repo.query!("""
    CREATE TEMP TRIGGER fail_user_attachment_insert
    BEFORE INSERT ON user_attachments
    BEGIN
      SELECT RAISE(ABORT, 'simulated attachment insert failure');
    END;
    """)

    for target <- [owner, owner.id] do
      assert {:error, %Ash.Error.Unknown{}} =
               Accounts.update_user_avatar(target, upload(), actor: owner)

      assert_receive {:upload, failed_key, false}
      assert_receive {:delete, ^failed_key, false}
      refute_receive {:delete, ^original_key, _}
    end

    Repo.query!("DROP TRIGGER fail_user_attachment_insert")

    loaded = Accounts.get_user_by_id!(owner.id, actor: owner, load: [avatar: :blob])
    assert loaded.avatar.id == original.avatar.id
    assert loaded.avatar.blob.id == original.avatar.blob.id
    assert Ash.get!(UserAttachment, original.avatar.id).id == original.avatar.id
    assert Ash.get!(Blob, original.avatar.blob.id).id == original.avatar.blob.id
    assert AshStorage.Operations.download(loaded.avatar.blob) == {:ok, image_bytes()}
    assert TestStorage.list_keys() == [original_key]
  end

  test "concurrent reads succeed while a slow food photo upload is in progress", %{owner: owner} do
    existing = Food.create_food_photo!(upload(), actor: owner)
    file = upload()
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        refute Repo.in_transaction?()
        send(parent, {:upload_started, self()})

        receive do
          :continue_upload -> TestStorage.upload(key, bytes, ctx)
        after
          3_000 -> {:error, :upload_gate_timeout}
        end
      end
    )

    upload_task = Task.async(fn -> Food.create_food_photo(file, actor: owner) end)

    assert_receive {:upload_started, uploader_pid}, 3_000

    # Because upload runs outside any DB transaction, concurrent reads do not block.
    assert [fetched] = Food.list_food_photos!(owner.id, page: [limit: 24]).results
    assert fetched.id == existing.id
    assert Accounts.get_public_profile!(owner.nickname).id == owner.id

    send(uploader_pid, :continue_upload)
    assert {:ok, created} = Task.await(upload_task, 3_000)

    ids =
      owner.id
      |> Food.list_food_photos!(page: [limit: 24])
      |> Map.fetch!(:results)
      |> Enum.map(& &1.id)

    assert Enum.sort(ids) == Enum.sort([existing.id, created.id])
  end

  test "concurrent reads succeed while a slow avatar upload and replacement delete run", %{
    owner: owner
  } do
    Accounts.update_user_avatar!(owner, upload(), actor: owner)
    file = upload()
    parent = self()

    InstrumentedStorage.stub(
      upload: fn key, bytes, ctx ->
        refute Repo.in_transaction?()
        send(parent, {:upload_started, self()})

        receive do
          :continue_upload -> TestStorage.upload(key, bytes, ctx)
        after
          3_000 -> {:error, :upload_gate_timeout}
        end
      end,
      delete: fn key, ctx ->
        refute Repo.in_transaction?()
        send(parent, {:delete_started, self()})

        receive do
          :continue_delete -> TestStorage.delete(key, ctx)
        after
          3_000 -> {:error, :delete_gate_timeout}
        end
      end
    )

    avatar_task = Task.async(fn -> Accounts.update_user_avatar(owner, file, actor: owner) end)

    assert_receive {:upload_started, uploader_pid}, 3_000
    assert Accounts.get_public_profile!(owner.nickname).id == owner.id
    send(uploader_pid, :continue_upload)

    assert_receive {:delete_started, deleter_pid}, 3_000
    assert Accounts.get_public_profile!(owner.nickname).id == owner.id
    send(deleter_pid, :continue_delete)

    assert {:ok, _updated} = Task.await(avatar_task, 3_000)
    assert length(TestStorage.list_keys()) == 1
  end
end
