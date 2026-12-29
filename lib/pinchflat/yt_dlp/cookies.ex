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

  @login_cookies ~w(SID HSID SSID SAPISID __Secure-1PSID __Secure-3PSID __Secure-1PAPISID __Secure-3PAPISID)

  def check_login do
    with {:ok, data} <- File.read(path()),
         true <- has_entries?(data) do
      now = System.system_time(:second)

      data
      |> String.splitter("\n")
      |> Enum.map(&login_expiry/1)
      |> Enum.reject(&is_nil/1)
      |> case do
        [] -> :no_login
        times -> if Enum.any?(times, &(&1 == 0 or &1 > now)), do: verify_login(), else: :expired
      end
    else
      _ -> :unavailable
    end
  end

  defp login_expiry(line) do
    fields = line |> String.replace_prefix("#HttpOnly_", "") |> String.split("\t", parts: 7)

    with [domain, _, _, _, expiry, name, value] when name in @login_cookies <- fields,
         true <- domain in [".youtube.com", "youtube.com", "www.youtube.com"],
         true <- String.trim(value) != "",
         {time, ""} <- Integer.parse(expiry) do
      time
    else
      _ -> nil
    end
  end

  defp verify_login do
    script = Path.join(:code.priv_dir(:pinchflat), "check_youtube_login.sh")
    executable = Application.fetch_env!(:pinchflat, :yt_dlp_executable)

    result =
      if limit = Application.get_env(:pinchflat, :yt_dlp_max_concurrent) do
        wrapper = Path.join(:code.priv_dir(:pinchflat), "cmd_wrapper.sh")
        jar = Path.absname(path())
        args = ["--yt-dlp-slots", to_string(limit), "--login-timeout", "30", "sh", script, jar, executable]
        System.cmd(wrapper, args, cd: Application.fetch_env!(:pinchflat, :tmpfile_directory), stderr_to_stdout: true)
      else
        System.cmd("sh", [script, path(), executable], stderr_to_stdout: true)
      end

    case result do
      {_, 0} -> :verified
      _ -> :inconclusive
    end
  rescue
    _ in [ArgumentError, ErlangError] -> :inconclusive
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
