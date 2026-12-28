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

  def hold(nil), do: nil

  def hold(message) do
    cond do
      verification?(message) -> :verification
      members_only?(message) -> :membership
      String.contains?(message, "Sign in to confirm") -> :sign_in
      String.contains?(message, "Video unavailable") -> :unavailable
      true -> nil
    end
  end

  def cookie_retry?(message), do: hold(message) in [:verification, :membership, :sign_in]
end
