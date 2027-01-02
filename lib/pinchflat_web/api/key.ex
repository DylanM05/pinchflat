defmodule PinchflatWeb.Api.Key do
  @moduledoc "Single instance API key stored as a SHA-256 digest in api_access. Only Access writes this row."
  use Ecto.Schema
  import Ecto.Query

  alias Pinchflat.Repo

  schema "api_access" do
    field :read_library, :boolean, default: false
    field :read_queue, :boolean, default: false
    field :mode, :string
    field :key_digest, :binary, redact: true
    field :generation, :integer, default: 0
  end

  def load do
    row = Repo.one!(from a in __MODULE__, where: a.id == 1)

    mode =
      case row.mode do
        "on" when not is_nil(row.key_digest) ->
          "on"

        "on" ->
          save_mode!("off")

        _ ->
          "off"
      end

    %{
      mode: mode,
      key_digest: row.key_digest,
      generation: row.generation,
      read_library: row.read_library,
      read_queue: row.read_queue
    }
  end

  def apply_change({:generate, digest, 0, grants}, state) do
    cond do
      not is_nil(state.key_digest) ->
        {:error, :already_exists}

      state.generation != 0 ->
        {:error, :stale}

      true ->
        from(a in __MODULE__, where: a.id == 1 and a.generation == 0 and is_nil(a.key_digest))
        |> Repo.update_all(
          [
            set: [
              read_library: grants.read_library,
              read_queue: grants.read_queue,
              key_digest: digest,
              generation: 1,
              mode: "on"
            ]
          ],
          log: false
        )
        |> result(:generated)
    end
  end

  def apply_change({:generate, _, _, _}, _), do: {:error, :stale}

  def apply_change({:regenerate, digest, expected_gen, grants}, _)
      when is_integer(expected_gen) and expected_gen in 1..2_147_483_647 do
    from(a in __MODULE__, where: a.id == 1 and a.generation == ^expected_gen and not is_nil(a.key_digest))
    |> Repo.update_all(
      [
        set: [read_library: grants.read_library, read_queue: grants.read_queue, key_digest: digest],
        inc: [generation: 1]
      ],
      log: false
    )
    |> result(:regenerated)
  end

  def apply_change({:regenerate, _, _, _}, _), do: {:error, :stale}

  def apply_change({:mode, "on"}, %{key_digest: nil}), do: {:error, :no_key}
  def apply_change({:mode, "on"}, _), do: {:ok, save_mode!("on")}
  def apply_change({:mode, "off"}, _), do: {:ok, save_mode!("off")}

  defp save_mode!(mode) when mode in ["off", "on"] do
    {1, _} = Repo.update_all(from(a in __MODULE__, where: a.id == 1), set: [mode: mode])
    mode
  end

  defp result({1, _}, value), do: {:ok, value}
  defp result({0, _}, _), do: {:error, :stale}
end
