defmodule PinchflatWeb.Api.Access do
  @moduledoc "Fixed-size API credentials and request counters, local to this instance."
  use GenServer

  alias Pinchflat.Repo
  alias PinchflatWeb.Api.Key

  @scopes ~w(status:read)
  @window 60_000

  # Endpoint tests own their fixtures, regardless of the host environment.
  def start_link(:test), do: :ignore

  def start_link(env) when is_atom(env) do
    start_link(Map.new(~w(API_TOKEN_DIGESTS API_PROXY_IP API_FORCE_DISABLE), &{&1, System.get_env(&1)}))
  end

  def start_link(env) when is_map(env), do: GenServer.start_link(__MODULE__, {:boot, env}, name: __MODULE__)

  def status, do: GenServer.call(__MODULE__, :status)
  def set_enabled(true), do: change({:mode, "on"})
  def set_enabled(false), do: change({:mode, "off"})

  def create(name, ["status:read"]) when is_binary(name) and byte_size(name) <= 100 do
    case String.trim(name) do
      "" -> {:error, :invalid_name}
      label -> issue(fn digest -> {:create, label, digest} end)
    end
  end

  def create(_, _), do: {:error, :invalid_key}

  def rotate(id, generation), do: issue(fn digest -> {:rotate, id, generation, digest} end)
  def revoke(id, generation), do: change({:revoke, id, generation})

  defp issue(command) do
    token = Base.encode16(:crypto.strong_rand_bytes(32), case: :lower)
    with {:ok, id} <- change(command.(:crypto.hash(:sha256, token))), do: {:ok, id, token}
  end

  defp change(command), do: GenServer.call(__MODULE__, {:change, command})

  def configure(nil, nil), do: nil
  def configure(nil, proxy), do: %{tokens: [], proxy: parse_proxy(proxy)}

  def configure(value, proxy) when is_binary(value) and byte_size(value) <= 8192 do
    entries = String.split(value, ",")
    if length(entries) > 32, do: invalid!()

    tokens = Enum.map(entries, &parse_entry/1)
    if length(Enum.uniq_by(tokens, &elem(&1, 0))) != length(tokens), do: invalid!()
    %{tokens: tokens, proxy: parse_proxy(proxy)}
  end

  def configure(_, _), do: invalid!()

  defp parse_entry(<<hex::binary-size(64), "=", scopes::binary>>) do
    with {:ok, digest} <- Base.decode16(hex, case: :lower),
         names = String.split(scopes, "+"),
         true <- Enum.uniq(names) == names and Enum.all?(names, &(&1 in @scopes)) do
      {digest, names}
    else
      _ -> invalid!()
    end
  end

  defp parse_entry(_), do: invalid!()

  defp parse_proxy(ip) when byte_size(ip) <= 45 do
    case :inet.parse_strict_address(:binary.bin_to_list(ip)) do
      {:ok, address} -> address
      _ -> invalid!()
    end
  end

  defp parse_proxy(_), do: invalid!()
  defp invalid!, do: raise(ArgumentError, "Invalid API_TOKEN_DIGESTS or API_PROXY_IP configuration")

  @impl true
  def init({:boot, vars}) do
    forced =
      case vars["API_FORCE_DISABLE"] do
        "true" -> true
        value when value in [nil, "false"] -> false
        _ -> raise ArgumentError, "API_FORCE_DISABLE must be true or false"
      end

    if forced, do: Key.save_mode!("off")
    proxy = vars["API_PROXY_IP"]
    entries = unless forced and is_nil(proxy), do: vars["API_TOKEN_DIGESTS"]
    env = configure(entries, proxy) || %{tokens: [], proxy: nil}
    count = unless forced and is_nil(proxy) and not is_nil(vars["API_TOKEN_DIGESTS"]), do: length(env.tokens)
    init(Map.merge(env, %{forced: forced, env_count: count}))
  end

  def init(env) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    # Wait for any pending writer before publishing credentials from a WAL snapshot.
    {:ok, saved} = Repo.transact(fn -> {:ok, Key.load(env)} end, mode: :immediate)
    state = Map.merge(env, saved)
    {:ok, reset(state)}
  end

  @impl true
  def handle_info(:reset, state), do: {:noreply, reset(state)}

  @impl true
  def handle_call(:status, _, state) do
    keys = Enum.map(state.keys, &Map.take(&1, [:id, :name, :generation]))
    info = Map.take(state, [:mode, :proxy, :forced, :env_count])
    {:reply, Map.merge(info, %{keys: keys, enabled: config() != nil}), state}
  end

  def handle_call({:change, command}, _, state) do
    # Close the read path before committing. If publication fails, the owner's
    # ETS table disappears and its supervisor reloads the committed state.
    result =
      Repo.transact(fn ->
        :ets.delete(__MODULE__, :config)

        with {:ok, value} <- Key.apply_change(command, state) do
          {:ok, {value, Key.load(state)}}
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
    if state.proxy, do: Process.send_after(self(), :reset, @window)
    publish(Map.merge(state, %{counters: %{}, rejected: :atomics.new(1, [])}))
  end

  defp publish(state) do
    managed = for key <- state.keys, do: {key.digest, ["status:read"]}
    all = state.tokens ++ managed

    counters =
      Map.new(all, fn {digest, _} ->
        {digest, Map.get_lazy(state.counters, digest, fn -> :atomics.new(1, []) end)}
      end)

    active =
      case state.mode do
        "inherit" -> state.tokens
        "on" -> all
        "off" -> []
      end

    if state.proxy && active != [] do
      tokens = for {digest, scopes} <- active, do: {digest, scopes, Map.fetch!(counters, digest)}
      :ets.insert(__MODULE__, {:config, %{tokens: tokens, proxy: state.proxy, rejected: state.rejected}})
    else
      :ets.delete(__MODULE__, :config)
    end

    %{state | counters: counters}
  end

  def config do
    :ets.lookup_element(__MODULE__, :config, 2, nil)
  rescue
    ArgumentError -> nil
  end

  def allow?(counter, limit), do: :atomics.add_get(counter, 1, 1) <= limit
end
