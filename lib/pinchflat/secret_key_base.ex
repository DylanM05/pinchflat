defmodule Pinchflat.SecretKeyBase do
  @moduledoc """
  Resolves the endpoint signing secret before the application starts.
  Self-hosted releases share a persistent file across migrations and restarts.
  """

  def resolve(nil, "selfhosted", config_path) do
    path = Path.join(config_path, ".secret_key_base")
    File.mkdir_p!(config_path)

    case File.read(path) do
      {:ok, secret} -> validate!(secret)
      {:error, :enoent} -> create!(path)
      {:error, reason} -> raise File.Error, reason: reason, action: "read", path: path
    end
  end

  def resolve(nil, _, _), do: raise("Set SECRET_KEY_BASE using mix phx.gen.secret")
  def resolve(secret, _, _), do: validate!(secret)

  defp create!(path) do
    secret = Base.encode64(:crypto.strong_rand_bytes(48))

    # Never overwrite an existing key or write secret bytes before restricting access.
    File.open!(path, [:write, :exclusive, :binary], fn file ->
      File.chmod!(path, 0o600)
      :ok = IO.binwrite(file, secret)
    end)

    secret
  end

  defp validate!(secret) do
    if byte_size(String.trim(secret)) < 64 do
      raise "SECRET_KEY_BASE or the stored .secret_key_base must contain at least 64 bytes"
    end

    secret
  end
end
