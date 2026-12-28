defmodule Pinchflat.YtDlp.Cookies do
  @moduledoc false

  def path, do: Path.join(Application.fetch_env!(:pinchflat, :extras_directory), "cookies.txt")

  # This only checks whether there is data to pass to yt-dlp. A file on
  # disk doesn't tell us whether YouTube will accept the session.
  def status do
    case File.read(path()) do
      {:ok, data} -> if has_entries?(data), do: :present, else: :empty
      {:error, :enoent} -> :missing
      {:error, _} -> :unreadable
    end
  end

  defp has_entries?(data) do
    data
    |> String.splitter("\n")
    |> Enum.any?(fn line ->
      case String.trim_leading(line) do
        "" -> false
        "#HttpOnly_" <> _ -> true
        "#" <> _ -> false
        _ -> true
      end
    end)
  end
end
