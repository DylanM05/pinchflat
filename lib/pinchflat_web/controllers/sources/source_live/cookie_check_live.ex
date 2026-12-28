defmodule PinchflatWeb.Sources.SourceLive.CookieCheckLive do
  use PinchflatWeb, :live_view

  alias Pinchflat.YtDlp.Cookies

  def mount(_, _, socket), do: {:ok, assign(socket, result: nil)}

  def render(assigns) do
    ~H"""
    <div class="mt-3 flex flex-wrap items-center gap-2 text-sm">
      <button type="button" phx-click="check" disabled={@result == :checking} class="underline">
        {if @result == :checking, do: "Checking…", else: "Check YouTube login"}
      </button>
      <span :if={is_nil(@result)} class="text-bodydark">Tests access to Watch Later without saving videos.</span>
      <span :if={@result && @result != :checking} role="status">{message(@result)}</span>
    </div>
    """
  end

  def handle_event("check", _, %{assigns: %{result: :checking}} = socket), do: {:noreply, socket}

  def handle_event("check", _, socket) do
    {:noreply, socket |> assign(result: :checking) |> start_async(:login, &Cookies.check_login/0)}
  end

  def handle_async(:login, {:ok, result}, socket), do: {:noreply, assign(socket, result: result)}
  def handle_async(:login, {:exit, _}, socket), do: {:noreply, assign(socket, result: :inconclusive)}

  defp message(:verified), do: "YouTube accepted your login. Each source still uses its own cookie setting."
  defp message(:expired), do: "Your YouTube login cookies have expired. Export a new cookies.txt."
  defp message(:unavailable), do: "Add a readable cookies.txt to the extras directory."
  defp message(:no_login), do: "No YouTube login cookies found. Export cookies while signed in."
  defp message(:inconclusive), do: "Could not confirm login. Check your connection or export fresh cookies."
end
