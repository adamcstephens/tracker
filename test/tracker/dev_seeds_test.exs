defmodule Tracker.DevSeedsTest do
  use Tracker.DataCase, async: false

  alias Tracker.Accounts.User
  alias Tracker.DevSeeds
  alias Tracker.Fixtures
  alias Tracker.Nixpkgs.Package
  alias Tracker.Notifications.Notification
  alias Tracker.Notifications.PackageSubscription

  @unseeded_resources [
    Tracker.Accounts.OAuthAuthorizationCode,
    Tracker.Accounts.OAuthClient,
    Tracker.Accounts.OAuthConsent,
    Tracker.Accounts.OAuthRefreshToken,
    Tracker.Ingestion.IngestionRun,
    Tracker.Ingestion.Pipeline,
    Tracker.Nixpkgs.ReconstructionJob,
    Tracker.Nixpkgs.ChangeReconcileSkip
  ]

  setup do
    path = Path.join(System.tmp_dir!(), "dev-seeds-#{System.unique_integer([:positive])}.json")
    Application.put_env(:tracker, :dev_login_file, path)

    on_exit(fn ->
      File.rm(path)
      Application.delete_env(:tracker, :dev_login_file)
    end)

    %{login_path: path}
  end

  test "initialization ignores derived resources when checking an empty database" do
    resources =
      Application.fetch_env!(:tracker, :ash_domains)
      |> Enum.flat_map(&Ash.Domain.Info.resources/1)

    assert Enum.any?(resources, &(Ash.Resource.Info.data_layer(&1) != AshPostgres.DataLayer))
    assert {:seeded, :initialized} = DevSeeds.initialize!(fn -> :initialized end)
    assert Repo.exists?("dev_seed_initializations")
  end

  test "initialization commits fixtures and marker without queued fanout", %{login_path: path} do
    logs =
      ExUnit.CaptureLog.capture_log(fn ->
        output = ExUnit.CaptureIO.capture_io(fn -> assert :ok = DevSeeds.run!() end)
        assert output =~ "/dev/login/"
      end)

    assert logs == ""
    credentials = File.read!(path)
    assert %{"username" => "dev", "token" => token} = Jason.decode!(credentials)
    assert byte_size(token) > 0
    assert {:ok, %User{github_username: "dev"}} = Tracker.DevLogin.authenticate(token)
    assert Repo.exists?("dev_seed_initializations")

    for {resource, rows} <- snapshot() do
      if resource in @unseeded_resources do
        assert rows == [], "unexpected operational fixtures for #{inspect(resource)}"
      else
        assert rows != [], "missing development records for #{inspect(resource)}"
      end
    end

    refute Repo.exists?(Oban.Job)
    assert :ok = DevSeeds.run!()
    assert File.read!(path) == credentials
    File.rm!(path)
    assert :ok = DevSeeds.run!()
    refute File.exists?(path)
  end

  test "repeat initialization preserves edits, deletions, subscriptions and read/saved state" do
    assert {:seeded, admin} = DevSeeds.initialize!()
    [package | _] = Repo.all(from p in Package, order_by: p.id)

    Repo.update_all(from(p in Package, where: p.id == ^package.id),
      set: [attribute: "developer-edited"]
    )

    [notification, deleted | _] = Notification.for_user!(%{}, actor: admin, page: false)
    notification = Notification.mark_read!(notification, actor: admin)
    notification = Notification.save!(notification, actor: admin)
    Notification.destroy!(deleted, actor: admin)

    [subscription | _] = PackageSubscription.for_user!(actor: admin)
    PackageSubscription.destroy!(subscription, actor: admin)
    new_package = Fixtures.package!("developer-added")
    new_subscription = PackageSubscription.subscribe!(new_package.id, nil, actor: admin)

    before = snapshot()
    assert :already_initialized = DevSeeds.initialize!(fn -> flunk("must not seed twice") end)
    assert snapshot() == before
    assert Repo.get!(Package, package.id).attribute == "developer-edited"
    assert Repo.get!(Notification, notification.id).read_at == notification.read_at
    assert Repo.get!(Notification, notification.id).saved == notification.saved
    refute Repo.get(Notification, deleted.id)
    refute Repo.get(PackageSubscription, subscription.id)
    assert Repo.get!(PackageSubscription, new_subscription.id)
  end

  test "first initialization refuses imported upstream data" do
    package = Fixtures.package!()
    assert_nonempty_rejected()
    assert Repo.get!(Package, package.id)
  end

  test "first initialization refuses a user-only database" do
    user = Fixtures.register_user!()
    assert_nonempty_rejected()
    assert Repo.get!(User, user.id)
  end

  test "first initialization refuses a job-only database" do
    job = Repo.insert!(Oban.Job.new(%{}, worker: "Tracker.Ingestion.StepWorker"))
    assert_nonempty_rejected()
    assert Repo.get!(Oban.Job, job.id)
  end

  test "a mid-seed exception rolls back both fixtures and marker and allows retry" do
    assert_raise RuntimeError, "seed interrupted", fn ->
      DevSeeds.initialize!(fn ->
        Tracker.DevSeed.Upstream.seed!() |> Tracker.DevSeed.Experience.seed!()
        raise "seed interrupted"
      end)
    end

    assert Enum.all?(snapshot(), fn {_resource, rows} -> rows == [] end)
    refute Repo.exists?(Oban.Job)
    refute Repo.exists?("dev_seed_initializations")
    assert {:seeded, :retried} = DevSeeds.initialize!(fn -> :retried end)
  end

  test "the seed script does nothing outside development" do
    original = Mix.env()
    on_exit(fn -> Mix.env(original) end)

    for environment <- [:test, :prod] do
      Mix.env(environment)
      Code.eval_file("priv/repo/seeds.exs")
      refute Repo.exists?("dev_seed_initializations")
      refute Repo.exists?(User)
      refute Repo.exists?(Package)
    end
  end

  test "the seed script does nothing in explicitly online development", %{login_path: path} do
    original_env = Mix.env()
    original_offline = Application.fetch_env!(:tracker, :offline)

    on_exit(fn ->
      Mix.env(original_env)
      Application.put_env(:tracker, :offline, original_offline)
    end)

    Mix.env(:dev)
    Application.put_env(:tracker, :offline, false)
    ExUnit.CaptureIO.capture_io(fn -> Code.eval_file("priv/repo/seeds.exs") end)
    refute Repo.exists?("dev_seed_initializations")
    refute Repo.exists?(User)
    refute Repo.exists?(Package)
    refute File.exists?(path)
  end

  defp assert_nonempty_rejected do
    assert_raise RuntimeError, ~r/nonempty.*mix ecto.reset/s, fn ->
      DevSeeds.initialize!(fn -> flunk("must reject before reading fixtures") end)
    end

    refute Repo.exists?("dev_seed_initializations")
  end

  defp snapshot do
    Application.fetch_env!(:tracker, :ash_domains)
    |> Enum.flat_map(&Ash.Domain.Info.resources/1)
    |> Enum.filter(&(Ash.Resource.Info.data_layer(&1) == AshPostgres.DataLayer))
    |> Enum.map(fn resource ->
      {resource, Enum.sort(Repo.all(resource))}
    end)
  end
end
