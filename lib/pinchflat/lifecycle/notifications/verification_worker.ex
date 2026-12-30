defmodule Pinchflat.Lifecycle.Notifications.VerificationWorker do
  @moduledoc false
  use Oban.Worker,
    queue: :default,
    max_attempts: 1,
    unique: [period: 3600, fields: [:worker], states: [:available, :executing, :completed, :discarded]]

  alias Pinchflat.Settings

  def notify(reason) when reason in [:verification, :sign_in] do
    if Settings.get!(:apprise_server) not in [nil, ""] do
      Oban.insert(new(%{}))
    end
  end

  def notify(_), do: :ok

  @impl Oban.Worker
  def perform(_) do
    server = Settings.get!(:apprise_server)
    runner = Application.fetch_env!(:pinchflat, :apprise_runner)

    if server in [nil, ""] do
      :ok
    else
      case runner.run(server,
             title: "[#{Pinchflat.display_name()}] YouTube needs verification",
             body:
               "YouTube blocked a download. Check your sign-in and cookies, then retry blocked downloads under Needs attention."
           ) do
        {:ok, _} -> :ok
        {:error, _} -> {:error, :notification_failed}
      end
    end
  end
end
