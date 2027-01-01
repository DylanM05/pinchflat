defmodule PinchflatWeb.Api.Admin do
  @moduledoc "Protect key management independently of the API enable switch."
  @behaviour Plug
  import Plug.Conn
  alias PinchflatWeb.Api
  alias PinchflatWeb.Api.Access

  @impl true
  def init(opts), do: opts

  def available?(conn) do
    Enum.all?([:basic_auth_username, :basic_auth_password], fn key ->
      value = Application.get_env(:pinchflat, key)
      is_binary(value) and String.trim(value) != ""
    end) and Api.transport(conn, Access.status().proxy) == :ok
  catch
    :exit, _ -> false
  end

  @impl true
  def call(conn, _) do
    conn =
      conn
      |> Phoenix.Controller.put_secure_browser_headers()
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header("content-security-policy", "frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("referrer-policy", "no-referrer")

    if available?(conn) do
      PinchflatWeb.Plugs.basic_auth(conn, [])
    else
      conn |> send_resp(403, "API key management requires a trusted HTTPS proxy and browser login.") |> halt()
    end
  end
end
