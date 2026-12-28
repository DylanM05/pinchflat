defmodule Pinchflat.YtDlp.DownloadError do
  @moduledoc false

  def verification?(message) do
    Regex.match?(~r/sign in to confirm you['’]re not a bot/iu, message)
  end

  def members_only?(message) do
    Regex.match?(
      ~r/this video is available to this channel['’]s members|join this channel to get access to members-only content/iu,
      message
    )
  end

  def cookie_retry?(message) do
    verification?(message) || members_only?(message) || String.contains?(message, "Sign in to confirm")
  end
end
