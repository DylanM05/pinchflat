defmodule PinchflatWeb.Settings.ApiAccessController do
  use PinchflatWeb, :controller
  alias PinchflatWeb.Api.Access

  def show(conn, _), do: page(conn, nil)

  def update(conn, _) do
    case change(conn.body_params) do
      {:ok, _, token} ->
        page(conn, token)

      {:ok, _} ->
        redirect(conn, to: ~p"/settings/api-access")

      {:error, reason} ->
        conn |> put_flash(:error, message(reason)) |> redirect(to: ~p"/settings/api-access")
    end
  end

  defp change(%{"action" => "create", "name" => name, "scope" => scope}), do: Access.create(name, [scope])
  defp change(%{"action" => "enable"}), do: Access.set_enabled(true)
  defp change(%{"action" => "disable"}), do: Access.set_enabled(false)

  defp change(%{"action" => action, "key_id" => id, "generation" => value})
       when is_binary(id) and byte_size(id) == 36 and is_binary(value) and byte_size(value) <= 10 do
    case {action, Integer.parse(value)} do
      {"rotate", {generation, ""}} -> Access.rotate(id, generation)
      {"revoke", {generation, ""}} -> Access.revoke(id, generation)
      _ -> {:error, :invalid}
    end
  end

  defp change(_), do: {:error, :invalid}

  defp message(:duplicate_name), do: "That name is already in use."
  defp message(:limit), do: "Revoke a key before adding another. The limit is 32."
  defp message(:stale), do: "This key changed. Check the current version before trying again."
  defp message(:no_keys), do: "Generate a key before enabling access."
  defp message(:forced_off), do: "API access is disabled by API_FORCE_DISABLE."
  defp message(_), do: "Check the key name and permission, then try again."

  defp page(conn, token) do
    render(conn, :show, access: Access.status(), token: token, base_url: base_url())
  end

  defp base_url do
    with url when is_binary(url) <- Application.get_env(:pinchflat, :api_base_url),
         {:ok, %URI{scheme: "https", host: host, userinfo: nil, query: nil, fragment: nil, path: path}} <- URI.new(url),
         true <- host not in [nil, ""] and is_binary(path) and String.ends_with?(path, "/api/v1") do
      url
    else
      _ -> nil
    end
  end
end
