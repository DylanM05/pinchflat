defmodule PinchflatWeb.Api.Access do
  @moduledoc "Single instance API credential and request counters, local to this instance."
  use GenServer

  alias Pinchflat.Repo
  alias PinchflatWeb.Api.Key

  @window 60_000

  # Endpoint tests own their fixtures, regardless of the host environment.
  def start_link(:test), do: :ignore
  def start_link(opts) when is_list(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)
  def start_link(_), do: start_link(force_disable: System.get_env("API_FORCE_DISABLE"))

  def status, do: GenServer.call(__MODULE__, :status)

  def safe_status do
    status()
  catch
    :exit, {:noproc, _} -> nil
  end

  def generate(expected_generation \\ 0, permissions \\ []) do
    issue(fn digest -> {:generate, digest, expected_generation, grants(permissions)} end)
  end

  def regenerate(expected_generation, permissions \\ []) do
    issue(fn digest -> {:regenerate, digest, expected_generation, grants(permissions)} end)
  end

  defp grants(opts) do
    %{read_library: opts[:read_library] == true, read_queue: opts[:read_queue] == true}
  end

  def set_enabled(true), do: change({:mode, "on"})
  def set_enabled(false), do: change({:mode, "off"})

  def config do
    :ets.lookup_element(__MODULE__, :config, 2, nil)
  rescue
    ArgumentError -> nil
  end

  def allow?(counter, limit), do: :atomics.add_get(counter, 1, 1) <= limit

  defp issue(command) do
    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)

    with {:ok, _} <- change(command.(:crypto.hash(:sha256, token))) do
      {:ok, :token, token}
    end
  end

  defp change(command), do: GenServer.call(__MODULE__, {:change, command})

  @impl true
  def init(:boot), do: init([])

  def init(opts) do
    forced =
      case opts[:force_disable] do
        "true" -> true
        value when value in [nil, "false"] -> false
        _ -> raise ArgumentError, "API_FORCE_DISABLE must be true or false"
      end

    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    # Wait for any pending writer before publishing credentials from a WAL snapshot.
    {:ok, saved} =
      Repo.transact(
        fn ->
          if forced, do: Key.apply_change({:mode, "off"}, %{})
          {:ok, Map.put(Key.load(), :forced, forced)}
        end,
        mode: :immediate
      )

    {:ok, reset(saved)}
  end

  @impl true
  def handle_info(:reset, state), do: {:noreply, reset(state)}

  @impl true
  def handle_call(:status, _, state) do
    has_key = not is_nil(state.key_digest)

    info = %{
      forced: state.forced,
      read_library: state.read_library,
      read_queue: state.read_queue,
      enabled: state.mode == "on" and has_key,
      has_key: has_key,
      generation: state.generation
    }

    {:reply, info, state}
  end

  def handle_call({:change, command}, _, %{forced: true} = state) when command != {:mode, "off"} do
    {:reply, {:error, :forced_off}, state}
  end

  def handle_call({:change, command}, _, state) do
    # Close the read path before committing. If publication fails, the owner's
    # ETS table disappears and its supervisor reloads the committed state.
    result =
      Repo.transact(fn ->
        :ets.delete(__MODULE__, :config)

        with {:ok, value} <- Key.apply_change(command, state) do
          {:ok, {value, Key.load()}}
        end
      end)

    case result do
      {:ok, {value, updated}} ->
        :telemetry.execute([:pinchflat, :api, :committed], %{count: 1})
        {:reply, {:ok, value}, publish(Map.merge(state, updated))}

      {:error, reason} ->
        {:reply, {:error, reason}, publish(state)}
    end
  end

  defp reset(state) do
    Process.send_after(self(), :reset, @window)
    publish(Map.merge(state, %{counters: %{}, rejected: :atomics.new(1, [])}))
  end

  defp publish(state) do
    counters =
      case state.key_digest do
        nil ->
          %{}

        digest ->
          %{digest => Map.get_lazy(state.counters, digest, fn -> :atomics.new(1, []) end)}
      end

    if not state.forced and state.mode == "on" and not is_nil(state.key_digest) do
      counter = Map.fetch!(counters, state.key_digest)

      :ets.insert(
        __MODULE__,
        {:config,
         %{
           read_library: state.read_library,
           read_queue: state.read_queue,
           digest: state.key_digest,
           counter: counter,
           rejected: state.rejected
         }}
      )
    else
      :ets.delete(__MODULE__, :config)
    end

    %{state | counters: counters}
  end
end
