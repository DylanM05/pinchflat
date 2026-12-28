defmodule Pinchflat.Build do
  @moduledoc false

  def revision(sha \\ System.get_env("PINCHFLAT_REVISION", "")) do
    if Regex.match?(~r/\A[0-9a-f]{40}\z/, sha), do: String.slice(sha, 0, 7)
  end

  def version(revision \\ revision()) do
    version = to_string(Application.spec(:pinchflat, :vsn))

    case revision do
      nil -> version
      sha -> "#{version} (#{sha})"
    end
  end
end
