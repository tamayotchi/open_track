defmodule OpenTrack.InstrumentedStorage do
  @moduledoc false
  @behaviour AshStorage.Service

  alias AshStorage.Service.Test, as: TestStorage

  def stub(callbacks) when is_list(callbacks) do
    Application.put_env(:open_track, __MODULE__, Map.new(callbacks))
  end

  def reset do
    Application.delete_env(:open_track, __MODULE__)
  end

  @impl true
  def upload(key, bytes, context) do
    case callback(:upload) do
      nil -> TestStorage.upload(key, bytes, context)
      fun -> fun.(key, bytes, context)
    end
  end

  @impl true
  def delete(key, context) do
    case callback(:delete) do
      nil -> TestStorage.delete(key, context)
      fun -> fun.(key, context)
    end
  end

  @impl true
  defdelegate download(key, context), to: TestStorage
  @impl true
  defdelegate exists?(key, context), to: TestStorage
  @impl true
  defdelegate url(key, context), to: TestStorage
  @impl true
  defdelegate direct_upload(key, context), to: TestStorage

  defp callback(name) do
    :open_track
    |> Application.get_env(__MODULE__, %{})
    |> Map.get(name)
  end
end
