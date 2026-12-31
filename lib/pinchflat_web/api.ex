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
    with true <- Access.allow?(:global, 600),
         :ok <- transport(conn, config.proxy),
         {:ok, digest, scopes} <- authenticate(auth, config.tokens),
         true <- Access.allow?(digest, 60) do
      dispatch(conn, scopes)
    else
      false ->
        error(put_resp_header(conn, "retry-after", "60"), 429, "rate_limited")

      :insecure ->
        error(conn, 403, "https_required")

      :unauthorized ->
        error(put_resp_header(conn, "www-authenticate", ~s(Bearer realm="pinchflat")), 401, "unauthorized")
    end
  end

  defp transport(conn, proxy) do
    # HTTP/2 can supply the scheme as request metadata even on cleartext sockets.
    case get_req_header(conn, "x-forwarded-proto") do
      ["https"] when not is_nil(proxy) -> if get_peer_data(conn).address == proxy, do: :ok, else: :insecure
      _ -> :insecure
    end
  end

  defp authenticate(["Bearer " <> token], tokens) when byte_size(token) == 64 do
    with {:ok, _} <- Base.decode16(token, case: :lower),
         digest = :crypto.hash(:sha256, token),
         [scopes] <- matching_scopes(tokens, digest) do
      {:ok, digest, scopes}
    else
      _ -> :unauthorized
    end
  end

  defp authenticate(_, _), do: :unauthorized

  defp matching_scopes(tokens, digest) do
    for {stored, scopes} <- tokens, Plug.Crypto.secure_compare(stored, digest), do: scopes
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
  defp json(conn, status, body), do: conn |> send_resp(status, Jason.encode!(body)) |> halt()
end
