defmodule PinchflatWeb.Settings.ApiAccessController do
  use PinchflatWeb, :controller

  alias Pinchflat.Settings
  alias PinchflatWeb.Api.Access

  def show(conn, _params), do: redirect(conn, to: ~p"/settings")

  def update(conn, _params) do
    conn =
      conn
      |> put_resp_header("x-frame-options", "DENY")
      |> put_resp_header("content-security-policy", "frame-ancestors 'none'; base-uri 'none'; form-action 'self'")
      |> put_resp_header("cache-control", "no-store")
      |> put_resp_header("referrer-policy", "no-referrer")

    case change(conn.body_params) do
      {:ok, :token, token} ->
        setting = Settings.record()
        changeset = Settings.change_setting(setting)

        conn
        |> put_view(html: PinchflatWeb.Settings.SettingHTML)
        |> render("show.html", changeset: changeset, api_access: Access.safe_status(), api_key: token)

      {:ok, _} ->
        redirect(conn, to: ~p"/settings")

      {:error, reason} ->
        conn |> put_flash(:error, message(reason)) |> redirect(to: ~p"/settings")
    end
  end

  defp change(%{"action" => "enable"}), do: Access.set_enabled(true)
  defp change(%{"action" => "disable"}), do: Access.set_enabled(false)

  defp change(%{"action" => action, "generation" => value} = params)
       when action in ["generate", "regenerate"] and is_binary(value) and byte_size(value) <= 10 do
    permissions = [read_library: params["read_library"] == "true", read_queue: params["read_queue"] == "true"]

    case {action, Integer.parse(value)} do
      {"generate", {generation, ""}} -> Access.generate(generation, permissions)
      {"regenerate", {generation, ""}} -> Access.regenerate(generation, permissions)
      _ -> {:error, :invalid}
    end
  end

  defp change(_), do: {:error, :invalid}

  defp message(:forced_off), do: "API access is disabled by API_FORCE_DISABLE."
  defp message(:already_exists), do: "An API key already exists. Regenerate it to replace it."
  defp message(:no_key), do: "Generate an API key before enabling access."
  defp message(:stale), do: "The API key changed. Refresh Settings and try again."
  defp message(_), do: "Invalid API access action. Refresh Settings and try again."
end
