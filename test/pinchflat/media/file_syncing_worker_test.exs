defmodule Pinchflat.Media.FileSyncingWorkerTest do
  use Pinchflat.DataCase

  import Pinchflat.MediaFixtures
  import Pinchflat.SourcesFixtures

  alias Pinchflat.Media.FileSyncingWorker

  describe "kickoff_with_task/3" do
    test "starts the worker" do
      source = source_fixture()

      assert [] = all_enqueued(worker: FileSyncingWorker)
      assert {:ok, _} = FileSyncingWorker.kickoff_with_task(source)
      assert [_] = all_enqueued(worker: FileSyncingWorker)
    end

    test "attaches a task" do
      source = source_fixture()

      assert {:ok, task} = FileSyncingWorker.kickoff_with_task(source)
      assert task.source_id == source.id
    end
  end

  describe "perform/1" do
    test "syncs multiple batches without touching other sources" do
      source = source_fixture()
      other = media_item_fixture()
      items = for _ <- 1..5, do: media_item_fixture(source_id: source.id)

      query = from m in Pinchflat.Media.MediaItem, where: m.source_id == ^source.id
      batches = Pinchflat.Media.stream_media_batches(query, 2)
      assert Enum.map(batches, &length/1) == [2, 2, 1]
      assert Enum.map(Stream.concat(batches), & &1.id) == Enum.map(items, & &1.id)

      assert :ok = perform_job(FileSyncingWorker, %{"id" => source.id})
      assert Enum.all?(Repo.all(query), &is_nil(&1.media_filepath))
      assert Repo.reload!(other).media_filepath == other.media_filepath
    end

    test "syncs file presence on disk" do
      source = source_fixture()
      media_item = media_item_fixture(%{media_filepath: "/tmp/missing.mp4", source_id: source.id})

      perform_job(FileSyncingWorker, %{"id" => source.id})
      updated_media_item = Repo.reload!(media_item)

      refute updated_media_item.media_filepath
    end
  end
end
