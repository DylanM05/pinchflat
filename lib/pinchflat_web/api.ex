defmodule PinchflatWeb.Api do
  @moduledoc "Isolated JSON API. All routes require an explicit scope."
  @behaviour Plug
  import Plug.Conn

  alias PinchflatWeb.Api.Access

  @impl true
  def init(opts), do: opts

  @impl true
  def call(%{path_info: [first | _]} = conn, _) do
    if String.downcase(URI.decode(first), :ascii) == "api", do: handle_api(conn), else: conn
  end

  def call(conn, _), do: conn

  defp handle_api(conn) do
    auth = get_req_header(conn, "authorization")

    conn =
      %{conn | req_headers: Enum.reject(conn.req_headers, fn {name, _} -> name == "authorization" end)}
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_content_type("application/json")

    case Access.config() do
      nil -> error(conn, 404, "not_found")
      config -> authorize(conn, auth, config)
    end
  end

  defp authorize(conn, auth, config) do
    with :ok <- transport(conn, config.proxy),
         {:ok, scopes, counter} <- authenticate(auth, config.tokens) do
      if Access.allow?(counter, 60), do: dispatch(conn, scopes), else: throttled(conn)
    else
      reason ->
        cond do
          not Access.allow?(config.rejected, 600) -> throttled(conn)
          reason == :insecure -> error(conn, 403, "https_required")
          true -> error(put_resp_header(conn, "www-authenticate", ~s(Bearer realm="pinchflat")), 401, "unauthorized")
        end
    end
  end

  defp throttled(conn), do: error(put_resp_header(conn, "retry-after", "60"), 429, "rate_limited")

  @doc false
  def transport(conn, proxy) do
    # HTTP/2 can supply the scheme as request metadata even on cleartext sockets.
    case get_req_header(conn, "x-forwarded-proto") do
      ["https"] when not is_nil(proxy) ->
        if normalize_ip(get_peer_data(conn).address) == normalize_ip(proxy), do: :ok, else: :insecure

      _ ->
        :insecure
    end
  end

  defp normalize_ip({0, 0, 0, 0, 0, 0xFFFF, _, _} = ip), do: :inet.ipv4_mapped_ipv6_address(ip)
  defp normalize_ip(ip), do: ip

  defp authenticate(["Bearer " <> token], tokens) when byte_size(token) == 64 do
    with {:ok, _} <- Base.decode16(token, case: :lower),
         digest = :crypto.hash(:sha256, token),
         [{scopes, counter}] <- matching_scopes(tokens, digest) do
      {:ok, scopes, counter}
    else
      _ -> :unauthorized
    end
  end

  defp authenticate(_, _), do: :unauthorized

  defp matching_scopes(tokens, digest) do
    for {stored, scopes, counter} <- tokens, Plug.Crypto.secure_compare(stored, digest), do: {scopes, counter}
  end

  defp dispatch(%{method: "GET", request_path: "/api/v1/status"} = conn, scopes) do
    cond do
      "status:read" not in scopes -> error(conn, 403, "forbidden")
      conn.query_string != "" -> error(conn, 400, "invalid_request")
      true -> json(conn, 200, %{status: "ok", api_version: 1})
    end
  end

  defp dispatch(conn, _), do: error(conn, 404, "not_found")

  defp error(conn, status, reason), do: json(conn, status, %{error: reason})
  defp json(conn, status, body), do: conn |> put_status(status) |> Phoenix.Controller.json(body) |> halt()
end
