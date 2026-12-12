defmodule Tracker.DevSeeds do
  @moduledoc """
  Initializes an empty development database once from the bundled dataset.

  The completion marker and fixtures commit together. A committed marker makes
  every later invocation a no-op, including local credential issuance. The Mix
  seed script selects development; application startup never calls this module.
  """

  import Ecto.Query

  alias Tracker.DevLogin
  alias Tracker.DevSeed.Experience
  alias Tracker.DevSeed.Upstream
  alias Tracker.Repo

  @fanout_workers [
    "Tracker.Notifications.NotificationFanoutRevisionWorker",
    "Tracker.Notifications.NotificationFanoutPropagationWorker"
  ]

  def run! do
    case initialize!() do
      {:seeded, admin} ->
        token = issue_login!(admin.github_username)

        IO.puts(
          "Development dataset initialized. Sign in at #{TrackerWeb.Endpoint.url()}/dev/login/#{token}"
        )

        :ok

      :already_initialized ->
        :ok
    end
  end

  @doc false
  def initialize!(seed_fun \\ &seed!/0) do
    {:ok, result} =
      Repo.transaction(fn ->
        case Repo.insert_all("dev_seed_initializations", [[id: 1]],
               on_conflict: :nothing,
               returning: [:id]
             ) do
          {0, []} ->
            :already_initialized

          {1, [_]} ->
            resources =
              Application.fetch_env!(:tracker, :ash_domains)
              |> Enum.flat_map(&Ash.Domain.Info.resources/1)
              |> Enum.filter(&(Ash.Resource.Info.data_layer(&1) == AshPostgres.DataLayer))

            ensure_empty!(resources)

            {:ok, admin, _notifications} =
              Ash.transact(resources, seed_fun, return_notifications?: true)

            Repo.delete_all(from job in Oban.Job, where: job.worker in @fanout_workers)
            {:seeded, admin}
        end
      end)

    result
  end

  defp ensure_empty!(resources) do
    tables =
      resources
      |> Enum.map(&AshPostgres.DataLayer.Info.table/1)
      |> Enum.uniq()

    if Enum.any?([Oban.Job | tables], &Repo.exists?/1) do
      raise "Cannot initialize development seeds in a nonempty database. " <>
              "To discard ALL local database data and rebuild explicitly, run mix ecto.reset."
    end
  end

  defp seed!, do: Upstream.seed!() |> Experience.seed!()

  defp issue_login!(username) do
    DevLogin.issue!(username)
  rescue
    error in File.Error ->
      IO.puts(
        :stderr,
        "Dataset committed, but local sign-in could not be written. Recover with: mix tracker.dev_user.create --username #{username} --admin --notifications 0"
      )

      reraise error, __STACKTRACE__
  end
end
