defmodule PinchflatWeb.Api.Key do
  @moduledoc "Managed status credentials. Only Access writes these records."
  use Ecto.Schema
  import Ecto.Query

  alias Pinchflat.Repo

  @primary_key {:id, :binary_id, autogenerate: true}
  schema "api_keys" do
    field :name, :string
    field :digest, :binary, redact: true
    field :generation, :integer, default: 1
  end

  def load(env) do
    keys = Repo.all(from k in __MODULE__, order_by: k.name, limit: 33)
    mode = Repo.one!(from a in "api_access", where: a.id == 1, select: a.mode)

    if length(keys) > 32 or Enum.any?(keys, &List.keymember?(env.tokens, &1.digest, 0)) do
      raise ArgumentError, "Invalid or conflicting API credentials"
    end

    mode =
      if mode == "on" and keys == [] and env.tokens == [] do
        save_mode!("off")
      else
        mode
      end

    %{keys: keys, mode: mode}
  end

  def save_mode!(mode) when mode in ["off", "on"] do
    {1, _} = Repo.update_all(from(a in "api_access", where: a.id == 1), set: [mode: mode])
    mode
  end

  def apply_change({:mode, "on"}, %{forced: true}), do: {:error, :forced_off}
  def apply_change({:mode, "on"}, %{proxy: nil}), do: {:error, :no_proxy}
  def apply_change({:mode, "on"}, %{tokens: [], keys: []}), do: {:error, :no_keys}
  def apply_change({:mode, mode}, _), do: {:ok, save_mode!(mode)}

  def apply_change({:create, name, digest}, state) do
    cond do
      length(state.keys) >= 32 -> {:error, :limit}
      Enum.any?(state.keys, &(&1.name == name)) -> {:error, :duplicate_name}
      true -> {:ok, Repo.insert!(%__MODULE__{name: name, digest: digest}, log: false).id}
    end
  end

  def apply_change({:rotate, id, generation, digest}, _) do
    current(id, generation)
    |> Repo.update_all([set: [digest: digest], inc: [generation: 1]], log: false)
    |> result(id)
  end

  def apply_change({:revoke, id, generation}, _) do
    current(id, generation) |> Repo.delete_all() |> result(id)
  end

  defp current(id, generation) do
    case Ecto.UUID.cast(id) do
      {:ok, uuid} when is_integer(generation) and generation in 1..2_147_483_647 ->
        from k in __MODULE__, where: k.id == ^uuid and k.generation == ^generation

      _ ->
        from k in __MODULE__, where: false
    end
  end

  defp result({1, _}, id), do: {:ok, id}
  defp result({0, _}, _), do: {:error, :stale}
end
