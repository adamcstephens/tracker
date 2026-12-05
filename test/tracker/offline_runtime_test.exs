defmodule Tracker.OfflineRuntimeTest do
  use Tracker.DataCase, async: false

  setup do
    previous = Application.get_env(:tracker, :offline, false)
    Application.put_env(:tracker, :offline, true)
    on_exit(fn -> Application.put_env(:tracker, :offline, previous) end)
  end

  test "persisted external jobs remain available with no running queue producers" do
    workers = [
      Tracker.Ingestion.StepWorker,
      Tracker.Nixpkgs.HydraStatusFetcher,
      Tracker.Nixpkgs.UpdateLogPageWorker
    ]

    jobs =
      Enum.map(workers, fn worker ->
        %{}
        |> worker.new()
        |> Oban.insert!()
      end)

    config =
      Application.fetch_env!(:tracker, :ash_domains)
      |> AshOban.config(Application.fetch_env!(:tracker, Oban))
      |> Tracker.Application.oban_config()
      |> Keyword.merge(name: __MODULE__, testing: :disabled, peer: false)

    assert config[:queues] == []
    assert config[:plugins] == []
    start_supervised!({Oban, config})

    assert Oban.config(__MODULE__).testing == :disabled
    assert Oban.check_all_queues(__MODULE__) == []

    for job <- jobs do
      persisted = Repo.get!(Oban.Job, job.id)
      assert persisted.state == "available"
      assert persisted.attempt == 0
    end
  end
end
