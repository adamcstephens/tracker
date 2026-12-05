defmodule Tracker.DevSeed.Experience do
  @moduledoc "Connected local accounts, inbox entries and inert operational examples for development seeds."

  alias Tracker.Accounts.{ApiToken, User}
  alias Tracker.DevSeed.Upstream.Context
  alias Tracker.Ingestion.{IngestionRun, Pipeline, StepGraph}
  alias Tracker.Nixpkgs.{ChangePackage, ChangeReconcileSkip, PackageHistory, ReconstructionJob}

  alias Tracker.Notifications.{
    ChannelSubscription,
    ChangeSubscription,
    Notification,
    PackageSubscription
  }

  def seed!(%Context{} = context) do
    user = accounts!()
    subscriptions!(context, user)
    notifications!(context, user)
    operations!(context)
    user
  end

  defp accounts! do
    user = register!("dev", -:erlang.phash2("dev")) |> User.grant_admin!(authorize?: false)
    register!("dev-reader", -:erlang.phash2("dev-reader"))

    service =
      User.create_service_account!("local-reconstruction", [:reconstruction_worker], actor: user)

    ApiToken.issue!(user.id, %{label: "Local personal API example"}, actor: user)
    token = ApiToken.issue!(service.id, %{label: "Revoked local worker example"}, actor: user)
    {:ok, _} = ApiToken.revoke(token.jti, actor: user)
    user
  end

  defp register!(username, github_id) do
    User.register_with_github!(
      %{
        user_info: %{"id" => github_id, "login" => username},
        oauth_tokens: %{"access_token" => "synthetic-offline-no-provider-access"}
      },
      authorize?: false
    )
  end

  defp subscriptions!(%Context{} = context, %User{} = user) do
    [channel | _] = context.channels
    [package, scoped_package | _] = context.packages
    PackageSubscription.subscribe!(package.id, nil, actor: user)
    PackageSubscription.subscribe!(scoped_package.id, channel.id, actor: user)
    Enum.each(context.channels, &ChannelSubscription.subscribe!(&1.id, actor: user))

    context.changes
    |> Enum.take(3)
    |> Enum.each(&ChangeSubscription.subscribe!(&1.id, nil, actor: user))
  end

  defp notifications!(%Context{} = context, %User{} = user) do
    package_ids = Enum.map(context.packages, & &1.id)

    context.revisions
    |> Enum.with_index()
    |> Enum.each(fn {revision, index} ->
      attrs = [
        channel_id: revision.channel_id,
        channel_revision_id: revision.id,
        occurred_at: revision.released_at
      ]

      notify!(user, :channel_revision_published, attrs, index)

      if revision.previous_channel_revision_id do
        revision
        |> PackageHistory.changed_types(package_ids)
        |> Enum.group_by(fn {_id, type} -> type end)
        |> Enum.each(fn {type, changes} ->
          changes
          |> Enum.sort()
          |> Enum.take(4)
          |> Enum.with_index()
          |> Enum.each(fn {{package_id, _type}, offset} ->
            notify!(user, type, Keyword.put(attrs, :package_id, package_id), index + offset)
          end)
        end)
      end
    end)

    context.changes
    |> Enum.filter(&(&1.state in [:open, :merged]))
    |> Enum.with_index()
    |> Enum.each(fn {change, index} ->
      type = if change.state == :merged, do: :package_change_merged, else: :package_change_opened
      occurred_at = if change.state == :merged, do: change.merged_at, else: change.gh_created_at
      reachable_channels = Tracker.Nixpkgs.Propagation.terminal_channels(change.base_ref)
      channel = Enum.find(context.channels, &(&1.name in reachable_channels))

      change.id
      |> ChangePackage.for_change!()
      |> Enum.take(4)
      |> Enum.each(fn link ->
        notify!(
          user,
          type,
          [
            package_id: link.package_id,
            change_id: change.id,
            channel_id: channel.id,
            occurred_at: occurred_at
          ],
          index
        )
      end)
    end)

    context.change_branches
    |> Enum.filter(& &1.channel_revision_id)
    |> Enum.with_index()
    |> Enum.each(fn {branch, index} ->
      revision = Enum.find(context.revisions, &(&1.id == branch.channel_revision_id))

      notify!(
        user,
        :change_propagated,
        [
          change_id: branch.change_id,
          change_branch_id: branch.id,
          channel_id: revision.channel_id,
          channel_revision_id: revision.id,
          occurred_at: revision.released_at
        ],
        index
      )
    end)
  end

  defp notify!(%User{} = user, type, attrs, index) do
    key =
      Enum.map_join(
        [
          type,
          attrs[:channel_revision_id],
          attrs[:change_id],
          attrs[:package_id],
          attrs[:change_branch_id]
        ],
        ":",
        &to_string/1
      )

    notification =
      Notification.create!(
        Keyword.merge(attrs, user_id: user.id, type: type, dedup_key: "dev:#{key}"),
        authorize?: false
      )

    if rem(index, 2) == 0, do: Notification.mark_read!(notification, actor: user)
    if rem(index, 4) < 2, do: Notification.save!(notification, actor: user)

    :ok
  end

  defp operations!(%Context{} = context) do
    last_revisions =
      Map.new(context.channels, fn channel ->
        {channel.id,
         context.revisions |> Enum.filter(&(&1.channel_id == channel.id)) |> List.last()}
      end)

    started_at =
      last_revisions |> Map.values() |> Enum.map(& &1.released_at) |> Enum.min(DateTime)

    completed = IngestionRun.create!(%{type: :backfill, started_at: started_at})

    failed =
      IngestionRun.create!(%{type: :cron_update, started_at: DateTime.add(started_at, 86400)})

    running =
      IngestionRun.create!(%{type: :cron_update, started_at: DateTime.add(started_at, 86400)})

    context.channels
    |> Enum.zip([:failed, :running, :stuck])
    |> Enum.each(fn {channel, status} ->
      revision = Map.fetch!(last_revisions, channel.id)

      predecessor =
        Pipeline.create!(%{
          channel_id: channel.id,
          revision: revision.revision,
          base_url: "https://releases.nixos.org/nixos/" <> revision.revision,
          released_at: revision.released_at,
          active_steps: StepGraph.steps_for(channel.name),
          sequence: 1,
          ingestion_run_id: completed.id
        })
        |> Pipeline.set_channel_revision_id!(revision.id)
        |> Pipeline.start!()

      predecessor =
        [
          :create_revision,
          :extract_hydra_packages,
          :load_packages,
          :load_options,
          :link_options,
          :finalize
        ]
        |> Enum.filter(&(&1 in predecessor.active_steps))
        |> Enum.reduce(predecessor, &Pipeline.complete_step!(&2, &1))
        |> Pipeline.mark_completed!()

      run = if status == :running, do: running, else: failed
      pipeline = future_pipeline!(predecessor, run) |> Pipeline.start!()

      case status do
        :failed ->
          pipeline =
            Pipeline.mark_failed!(
              pipeline,
              :create_revision,
              "Synthetic offline example: release metadata is incomplete"
            )

          future_pipeline!(pipeline, failed)

        :stuck ->
          Pipeline.mark_stuck!(
            pipeline,
            :create_revision,
            "Synthetic offline example: retry budget exhausted"
          )

        :running ->
          pipeline
      end
    end)

    IngestionRun.mark_completed!(completed)
    IngestionRun.mark_failed!(failed)

    change = Enum.find(context.changes, &(&1.state == :merged))

    ReconstructionJob.create_internal!(
      %{
        change_id: change.id,
        claimed_at: change.merged_at,
        lease_expires_at: DateTime.add(change.merged_at, 3600),
        lease_token: "synthetic-offline-expired-lease",
        status: :failed
      },
      authorize?: false
    )
    |> ReconstructionJob.update_internal!(
      %{last_error: "Synthetic offline example: local reconstruction failed"},
      authorize?: false
    )

    last_number = context.changes |> Enum.map(& &1.number) |> Enum.max()

    ChangeReconcileSkip.record!([
      %{number: last_number + 1, kind: :issue},
      %{number: last_number + 2, kind: :not_found}
    ])
  end

  defp future_pipeline!(%Pipeline{} = predecessor, %IngestionRun{} = run) do
    revision = :crypto.hash(:sha, "dev:#{predecessor.revision}") |> Base.encode16(case: :lower)

    Pipeline.create!(%{
      channel_id: predecessor.channel_id,
      revision: revision,
      base_url: "https://releases.nixos.org/nixos/" <> revision,
      released_at: DateTime.add(predecessor.released_at, 86400),
      active_steps: predecessor.active_steps,
      sequence: predecessor.sequence + 1,
      ingestion_run_id: run.id,
      predecessor_id: predecessor.id
    })
  end
end
