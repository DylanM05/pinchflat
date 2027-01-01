defmodule PinchflatWeb.Pages.PageHTML do
  use PinchflatWeb, :html

  embed_templates "page_html/*"

  defp storage_color(rank) do
    Enum.at(~w(bg-primary bg-teal-400 bg-amber-400 bg-violet-400 bg-sky-400), rank, "bg-bodydark2")
  end

  defp share(bytes, total) when bytes > 0 and bytes * 1000 < total, do: "<0.1%"
  defp share(bytes, total), do: "#{Float.round(100 * bytes / total, 1)}%"
end
