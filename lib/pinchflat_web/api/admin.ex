defmodule PinchflatWeb.Api.Admin do
  @moduledoc "Protect key management independently of the API enable switch."
  @behaviour Plug
  import Plug.Conn
  alias PinchflatWeb.Api
  alias PinchflatWeb.Api.Access

  @impl true
  def init(opts), do: opts

  def available?(conn), do: credentials(conn) != nil

  defp credentials(conn) do
    username = Application.get_env(:pinchflat, :basic_auth_username)
    password = Application.get_env(:pinchflat, :basic_auth_password)

    if is_binary(username) and String.trim(username) != "" and
         is_binary(password) and String.trim(password) != "" and
         Api.transport(conn, Access.status().proxy) == :ok do
      [username: username, password: password, realm: "Pinchflat"]
    end
  catch
    :exit, _ -> nil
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

    case credentials(conn) do
      nil ->
        conn |> send_resp(403, "API key management requires a trusted HTTPS proxy and browser login.") |> halt()

      opts ->
        Plug.BasicAuth.basic_auth(conn, opts)
    end
  end
end
