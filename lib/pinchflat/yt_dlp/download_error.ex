defmodule Pinchflat.YtDlp.DownloadError do
  @moduledoc false

  def verification?(message) do
    Regex.match?(~r/sign in to confirm you['’]re not a bot/iu, message)
  end

  def cookie_retry?(message) do
    verification?(message) ||
      String.contains?(message, ["Sign in to confirm", "This video is available to this channel's members"])
  end
end
