defmodule PinchflatWeb.Api.Access do
  @moduledoc "Fixed-size API credentials and request counters, local to this instance."
  use GenServer

  @scopes ~w(status:read)
  @window 60_000

  # Endpoint tests own their fixtures, regardless of the host environment.
  def start_link(:test), do: :ignore

  def start_link(_) do
    case configure(System.get_env("API_TOKEN_DIGESTS"), System.get_env("API_PROXY_IP")) do
      nil -> :ignore
      config -> GenServer.start_link(__MODULE__, config)
    end
  end

  def configure(nil, nil), do: nil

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
  def init(config) do
    :ets.new(__MODULE__, [:named_table, :protected, read_concurrency: true])
    reset(config)
    {:ok, config}
  end

  @impl true
  def handle_info(:reset, config) do
    reset(config)
    {:noreply, config}
  end

  # Swap the entire window at once. Untrusted input never allocates a bucket.
  defp reset(config) do
    tokens = for {digest, scopes} <- config.tokens, do: {digest, scopes, :atomics.new(1, [])}
    window = %{tokens: tokens, proxy: config.proxy, rejected: :atomics.new(1, [])}
    :ets.insert(__MODULE__, {:config, window})
    Process.send_after(self(), :reset, @window)
  end

  def config do
    :ets.lookup_element(__MODULE__, :config, 2, nil)
  rescue
    ArgumentError -> nil
  end

  def allow?(counter, limit), do: :atomics.add_get(counter, 1, 1) <= limit
end
