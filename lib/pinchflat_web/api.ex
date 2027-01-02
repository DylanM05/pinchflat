defmodule PinchflatWeb.Api do
  @moduledoc "Isolated JSON API authenticated via X-Api-Key or Authorization Bearer header."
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
    api_keys = header_values(conn.req_headers, "x-api-key")
    auth = header_values(conn.req_headers, "authorization")

    req_headers =
      Enum.reject(conn.req_headers, fn {name, _} ->
        String.downcase(name, :ascii) in ["authorization", "x-api-key"]
      end)

    conn =
      %{conn | req_headers: req_headers}
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("x-content-type-options", "nosniff")
      |> put_resp_content_type("application/json")

    case Access.config() do
      nil -> error(conn, 404, "not_found")
      config -> authorize(conn, api_keys, auth, config)
    end
  end

  defp header_values(headers, target) do
    for {name, value} <- headers, String.downcase(name, :ascii) == target, do: value
  end

  defp authorize(conn, api_keys, auth, config) do
    case authenticate(api_keys, auth, config.digest) do
      :ok ->
        if Access.allow?(config.counter, 60), do: dispatch(conn, config.read_library), else: throttled(conn)

      :unauthorized ->
        if Access.allow?(config.rejected, 600) do
          error(put_resp_header(conn, "www-authenticate", ~s(Bearer realm="pinchflat")), 401, "unauthorized")
        else
          throttled(conn)
        end
    end
  end

  defp throttled(conn), do: error(put_resp_header(conn, "retry-after", "60"), 429, "rate_limited")

  defp authenticate([token], [], digest), do: verify_token(token, digest)
  defp authenticate([], ["Bearer " <> token], digest), do: verify_token(token, digest)
  defp authenticate(_, _, _), do: :unauthorized

  defp verify_token(token, digest) when byte_size(token) == 64 do
    with {:ok, _} <- Base.decode16(token, case: :lower),
         true <- Plug.Crypto.secure_compare(digest, :crypto.hash(:sha256, token)) do
      :ok
    else
      _ -> :unauthorized
    end
  end

  defp verify_token(_, _), do: :unauthorized

  defp dispatch(%{method: "GET", request_path: "/api/v1/status"} = conn, _) do
    if conn.query_string != "" do
      error(conn, 400, "invalid_request")
    else
      json(conn, 200, %{status: "ok", api_version: 1})
    end
  end

  defp dispatch(%{method: "GET", request_path: "/api/v1/" <> path} = conn, read_library) do
    case PinchflatWeb.Api.Library.get(path, conn.query_string, read_library) do
      {:ok, body} -> json(conn, 200, body)
      :forbidden -> error(conn, 403, "forbidden")
      :invalid -> error(conn, 400, "invalid_request")
      :missing -> error(conn, 404, "not_found")
    end
  end

  defp dispatch(conn, _), do: error(conn, 404, "not_found")

  defp error(conn, status, reason), do: json(conn, status, %{error: reason})
  defp json(conn, status, body), do: conn |> put_status(status) |> Phoenix.Controller.json(body) |> halt()
end
