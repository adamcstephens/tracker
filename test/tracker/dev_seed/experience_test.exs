defmodule Tracker.DevSeed.ExperienceTest do
  use TrackerWeb.ConnCase, async: false

  alias Tracker.Accounts.{ApiToken, Token, User, UserIdentity}
  alias Tracker.DevSeed.{Experience, Upstream}
  alias Tracker.Ingestion.{IngestionRun, Pipeline}
  alias Tracker.Nixpkgs.{ChangeReconcileSkip, ReconstructionJob}

  alias Tracker.Notifications.{
    ChannelSubscription,
    ChangeSubscription,
    Inbox,
    Notification,
    PackageSubscription
  }

  setup do
    path =
      Path.join(System.tmp_dir!(), "experience-login-#{System.unique_integer([:positive])}.json")

    previous_path = Tracker.DevLogin.path()
    Application.put_env(:tracker, :dev_login_file, path)

    on_exit(fn ->
      File.rm(path)
      Application.put_env(:tracker, :dev_login_file, previous_path)
    end)
  end

  test "connected local accounts, subscriptions and visible grouped inbox cover the offline experience",
       %{conn: conn} do
    assert Code.ensure_loaded?(Experience)
    context = Upstream.seed!()
    jobs_before = Tracker.Repo.aggregate(Oban.Job, :count)
    user = Experience.seed!(context)

    assert user.github_username == "dev"
    assert :admin in user.roles
    identities = Ash.read!(UserIdentity, authorize?: false)
    assert Enum.count(identities) == 2
    assert Enum.any?(identities, &(&1.user_id == user.id))
    assert Ash.count!(Token, authorize?: false) >= 2
    assert {:ok, _, _} = AshAuthentication.Jwt.token_for_user(user)
    login_token = Tracker.DevLogin.issue!(user.github_username)
    conn = get(conn, ~p"/dev/login/#{login_token}")
    assert redirected_to(conn) == ~p"/"
    assert conn |> recycle() |> get(~p"/account/settings") |> html_response(200)

    service = User.get_by_github_username!("service:local-reconstruction", authorize?: false)
    assert :reconstruction_worker in service.roles

    assert [%{issued_by_user_id: issuer, revoked_by_user_id: revoker}] =
             ApiToken.list_for_actor!(actor: service)

    assert issuer == user.id
    assert revoker == user.id
    assert [%{revoked_at: nil}] = ApiToken.list_for_actor!(actor: user)

    assert length(PackageSubscription.for_user!(actor: user)) >= 2
    assert length(ChannelSubscription.for_user!(actor: user)) == length(context.channels)
    assert length(ChangeSubscription.for_user!(actor: user)) >= 2

    notifications = Notification.matching!(actor: user)

    assert MapSet.new(notifications, & &1.type) ==
             MapSet.new([
               :package_version_changed,
               :package_added,
               :package_removed,
               :package_change_opened,
               :package_change_merged,
               :channel_revision_published,
               :change_propagated
             ])

    assert MapSet.new(notifications, &{is_nil(&1.read_at), &1.saved}) ==
             MapSet.new([{true, true}, {true, false}, {false, true}, {false, false}])

    assert {:ok, first} = Inbox.page([], user)
    assert first.count > 25
    assert length(first.entries) == 25
    assert {:ok, second} = Inbox.page([], user, offset: 25)
    assert second.entries != []

    assert MapSet.disjoint?(
             MapSet.new(first.entries, & &1.key),
             MapSet.new(second.entries, & &1.key)
           )

    assert {:ok, expanded} = Inbox.members([], user, first.entries)
    assert Enum.count(expanded, &(&1.row_count > 3 and length(&1.rows) == 3)) > 1
    assert {:ok, saved} = Inbox.page([saved_only: true], user)
    assert saved.entries != []
    assert {:ok, unread} = Inbox.page([unread_only: true], user)
    assert unread.entries != []

    for notification <- notifications do
      assert notification.channel_id in Enum.map(context.channels, & &1.id)

      if notification.package_id,
        do: assert(notification.package_id in Enum.map(context.packages, & &1.id))

      if notification.channel_revision_id,
        do: assert(notification.channel_revision_id in Enum.map(context.revisions, & &1.id))

      if notification.change_id,
        do: assert(notification.change_id in Enum.map(context.changes, & &1.id))

      if notification.change_branch_id,
        do: assert(notification.change_branch_id in Enum.map(context.change_branches, & &1.id))

      if notification.type in [:package_change_opened, :package_change_merged] do
        change = Enum.find(context.changes, &(&1.id == notification.change_id))
        channel = Enum.find(context.channels, &(&1.id == notification.channel_id))
        assert channel.name in Tracker.Nixpkgs.Propagation.terminal_channels(change.base_ref)
      end
    end

    runs = IngestionRun.read!()
    assert MapSet.new(runs, & &1.status) == MapSet.new([:completed, :failed, :running])
    pipelines = Pipeline.read!()

    assert MapSet.new(pipelines, & &1.status) ==
             MapSet.new([:completed, :failed, :stuck, :running, :pending])

    assert Enum.all?(
             Enum.filter(pipelines, &(&1.status in [:failed, :stuck])),
             &(&1.error != nil and &1.failed_step != nil)
           )

    assert Enum.all?(pipelines, &(&1.ingestion_run_id in Enum.map(runs, fn run -> run.id end)))

    for pipeline <- pipelines do
      if pipeline.status == :completed do
        assert pipeline.channel_revision_id in Enum.map(context.revisions, & &1.id)
        assert MapSet.new(pipeline.completed_steps) == MapSet.new(pipeline.active_steps)
      else
        assert pipeline.channel_revision_id == nil
        assert pipeline.completed_steps == []
        predecessor = Enum.find(pipelines, &(&1.id == pipeline.predecessor_id))
        assert DateTime.after?(pipeline.released_at, predecessor.released_at)
        assert predecessor.channel_id == pipeline.channel_id
        if pipeline.status != :pending, do: assert(predecessor.status == :completed)
      end
    end

    assert [%{status: :failed, last_error: error}] =
             Ash.read!(ReconstructionJob, authorize?: false)

    assert error =~ "offline"
    assert MapSet.new(ChangeReconcileSkip.read!(), & &1.kind) == MapSet.new([:issue, :not_found])
    assert Tracker.Repo.aggregate(Oban.Job, :count) == jobs_before
  end
end
