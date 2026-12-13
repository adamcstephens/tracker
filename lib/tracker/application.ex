defmodule Tracker.Application do
  @moduledoc """
  Starts the application services and applies runtime integration policy.

  Offline runtime retains local services while disabling all background job
  processing and Discord connections.
  """

  use Application

  @impl Application
  def start(_type, _args) do
    Oban.Telemetry.attach_default_logger(:debug)

    children = [
      Tracker.PromEx,
      Tracker.Repo,
      {Tracker.GitServer, Application.get_env(:tracker, Tracker.GitServer, [])},
      Tracker.GitHub.RateLimitCache,
      # Isolates ingestion step execution so a step crash (including one from a
      # linked subtask) is reported back rather than killing the StepWorker.
      {Task.Supervisor, name: Tracker.Ingestion.StepTaskSupervisor},
      {Oban,
       Application.fetch_env!(:tracker, :ash_domains)
       |> AshOban.config(Application.fetch_env!(:tracker, Oban))
       |> oban_config()},
      GitHub.Auth.Cache,
      TrackerWeb.Telemetry,
      {Phoenix.PubSub, name: Tracker.PubSub},
      {Finch, [name: Tracker.Finch] ++ Application.get_env(:tracker, Tracker.Finch, [])},
      # Start a worker by calling: Tracker.Worker.start_link(arg)
      # {Tracker.Worker, arg},
      # Start to serve requests, typically the last entry
      TrackerWeb.Endpoint,
      {AshAuthentication.Supervisor, [otp_app: :tracker]},
      {AshAuthentication.Oauth2Server.Supervisor, otp_app: :tracker}
    ]

    children = children ++ discord_children()

    # See https://hexdocs.pm/elixir/Supervisor.html
    # for other strategies and supported options
    opts = [strategy: :one_for_one, name: Tracker.Supervisor]
    Supervisor.start_link(children, opts)
  end

  # Tell Phoenix to update the endpoint configuration
  # whenever the application is updated.
  @impl Application
  def config_change(changed, _new, removed) do
    TrackerWeb.Endpoint.config_change(changed, removed)
    :ok
  end

  @doc false
  def oban_config(config) do
    if Application.get_env(:tracker, :offline, false) do
      Keyword.merge(config, queues: [], plugins: [])
    else
      github_oban_config(config)
    end
  end

  defp github_oban_config(config) do
    if Tracker.GitHub.enabled?() do
      config
    else
      github_workers = [
        Tracker.Nixpkgs.ChangeDiscoveryWorker,
        Tracker.Nixpkgs.ChangeRefreshWorker,
        Tracker.Nixpkgs.BackportReconcileWorker,
        Tracker.Nixpkgs.ChangeArtifactReconcileWorker,
        Tracker.Nixpkgs.ChangeReconcileWorker,
        Tracker.Nixpkgs.CommitterSyncWorker,
        Tracker.Ingestion.CronWorker
      ]

      Keyword.update(config, :plugins, [], fn plugins ->
        Enum.map(plugins, fn
          {Oban.Plugins.Cron, opts} ->
            {Oban.Plugins.Cron,
             Keyword.update(opts, :crontab, [], fn entries ->
               Enum.reject(entries, &(elem(&1, 1) in github_workers))
             end)}

          plugin ->
            plugin
        end)
      end)
    end
  end

  @doc false
  def discord_children do
    case {Application.get_env(:tracker, :offline, false), Application.get_env(:nostrum, :token)} do
      {false, token} when is_binary(token) and token != "" ->
        [Nostrum.Application, Tracker.Discord.Consumer]

      _ ->
        []
    end
  end
end
