defmodule Pinchflat.Lifecycle.Notifications.VerificationWorkerTest do
  use Pinchflat.DataCase

  alias Pinchflat.Settings
  alias Pinchflat.Lifecycle.Notifications.VerificationWorker

  test "requires an endpoint and an explicit sign-in or verification hold" do
    VerificationWorker.notify(:verification)
    Settings.set(apprise_server: "server")
    Enum.each([nil, :unavailable, :membership], &VerificationWorker.notify/1)
    refute_enqueued(worker: VerificationWorker)
  end

  test "shares a cooldown across downloads, including after delivery" do
    Settings.set(apprise_server: "server")
    {:ok, job} = VerificationWorker.notify(:verification)
    assert job.args == %{}
    assert {:ok, %{conflict?: true}} = VerificationWorker.notify(:sign_in)
    Repo.update!(Ecto.Changeset.change(job, state: "completed"))
    assert {:ok, %{conflict?: true}} = VerificationWorker.notify(:verification)
  end

  test "uses the current endpoint and returns a generic failure" do
    Settings.set(apprise_server: "server")

    expect(AppriseRunnerMock, :run, fn "server", opts ->
      assert opts[:body] =~ "cookies"
      {:error, "secret"}
    end)

    assert {:error, :notification_failed} = perform_job(VerificationWorker, %{})
    Settings.set(apprise_server: nil)
    assert :ok = perform_job(VerificationWorker, %{})
  end
end

defmodule Pinchflat.Lifecycle.Notifications.VerificationConcurrencyTest do
  use ExUnit.Case
  alias Ecto.Adapters.SQL.Sandbox
  alias Pinchflat.Repo
  alias Pinchflat.Lifecycle.Notifications.VerificationWorker

  test "simultaneous failures on separate connections enqueue one alert" do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          Sandbox.unboxed_run(Repo, fn ->
            send(parent, :ready)

            receive do
              :go -> VerificationWorker.enqueue()
            end
          end)
        end)
      end

    for _ <- tasks, do: assert_receive(:ready, 5000)
    for task <- tasks, do: send(task.pid, :go)

    jobs =
      Enum.map(tasks, fn task ->
        {:ok, job} = Task.await(task)
        job
      end)

    on_exit(fn ->
      Sandbox.unboxed_run(Repo, fn ->
        for job <- jobs, !job.conflict?, do: Repo.delete!(job)
      end)
    end)

    assert Enum.count(jobs, & &1.conflict?) == 1
    assert length(Enum.uniq_by(jobs, & &1.id)) == 1
  end
end
