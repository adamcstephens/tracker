defmodule Tracker.Nixpkgs.Change do
  @moduledoc """
  Recorded pull requests and their package, file, backport, and channel associations.

  Inspection actions return stored channel data only, not Git revision differences.
  Relationship counts describe stored associations, not artifact completeness.
  """
  use Ash.Resource,
    otp_app: :tracker,
    domain: Tracker.Nixpkgs,
    data_layer: AshPostgres.DataLayer,
    authorizers: [Ash.Policy.Authorizer],
    notifiers: [Ash.Notifier.PubSub]

  require Ash.Expr
  require Ash.Query

  alias Tracker.Nixpkgs.Preparations.TrigramSearch

  defp revision_reference do
    Ash.Query.select(Tracker.Nixpkgs.ChannelRevision, [:revision, :released_at])
  end

  postgres do
    table "changes"
    repo Tracker.Repo

    custom_indexes do
      index [:backport_checked_at, :number]
      index [:backport_retry_at]
    end
  end

  code_interface do
    define :read
    define :list, args: [{:optional, :search}, {:optional, :base_ref}, {:optional, :channel_name}]
    define :get_by_number, action: :read, get_by: [:number]
    define :get_by_node_id, action: :read, get_by: [:node_id]
    define :by_package, args: [:package_id, {:optional, :channel_name}, {:optional, :at}]
    define :list_package_changes, args: [:package, :channel]
    define :list_recent_changes, args: [:from, :to]
    define :get_change_details, args: [:number], not_found_error?: false
    define :by_files, args: [:file_ids, {:optional, :limit}]
    define :by_maintainer_github_id, args: [:github_id, {:optional, :channel_name}]
    define :update_package_count
    define :update_processing_status
    define :set_files_over_limit
    define :set_node_id
    define :list_missing_node_ids
    define :bulk_upsert, args: [:number]
    define :distinct_base_refs
    define :preexisting_for_diff, args: [:numbers]
    define :max_gh_updated_at
    define :max_number
    define :numbers_in_range, args: [:lo, :hi]
    define :stalest_unfinished
    define :merged_artifact_backlog, args: [:in_flight]
    define :head_artifact_backlog, args: [:in_flight]
    define :in_flight_propagation
    define :for_channel_link, args: [:branch_name]
    define :updated_since, args: [:since, {:optional, :states}]
    define :refresh_from_graphql
    define :touch_last_checked
    define :mark_dormant
    define :mark_not_found
    define :dashboard_recent
    define :backport_backlog
    define :backport_retry_backlog
    define :backport_historical_backlog
    define :by_numbers, args: [:numbers]
    define :mark_backport_checked
  end

  actions do
    defaults [:read]

    read :list_package_changes do
      description "Recorded PRs affecting a package on a channel; not a Git revision diff."
      argument :package, :string, allow_nil?: false
      argument :channel, :string, allow_nil?: false

      pagination do
        offset? true
        countable true
        default_limit 20
        max_page_size 100
      end

      filter expr(
               exists(change_packages, package.attribute == ^arg(:package)) and
                 exists(
                   change_branches,
                   branch_name == ^arg(:channel) and channel.name == ^arg(:channel)
                 )
             )

      prepare build(sort: [number: :desc])

      prepare fn query, _context ->
        case Ash.Query.get_argument(query, :channel) do
          nil ->
            query

          channel ->
            branches =
              Tracker.Nixpkgs.ChangeBranch
              |> Ash.Query.filter(branch_name == ^channel)
              |> Ash.Query.load(channel_revision: revision_reference())

            Ash.Query.load(query, change_branches: branches)
        end
      end
    end

    read :list_recent_changes do
      description "Recorded PRs created in a half-open UTC window, newest first."
      argument :from, :utc_datetime, allow_nil?: false
      argument :to, :utc_datetime, allow_nil?: false
      argument :base_ref, :string
      argument :state, :atom, constraints: [one_of: [:draft, :open, :closed, :merged]]

      pagination do
        offset? true
        default_limit 20
        max_page_size 100
      end

      filter expr(
               gh_created_at >= ^arg(:from) and gh_created_at < ^arg(:to) and
                 (is_nil(^arg(:base_ref)) or base_ref == ^arg(:base_ref)) and
                 (is_nil(^arg(:state)) or state == ^arg(:state))
             )

      prepare build(sort: [gh_created_at: :desc, number: :desc])
    end

    read :get_change_details do
      description "Stored PR details with paged associations and full recorded association counts."
      get? true
      argument :number, :integer, allow_nil?: false

      argument :channel, :string,
        description: "Channel whose linked revision supplies package positions, when recorded."

      argument :association_limit, :integer,
        allow_nil?: false,
        default: 20,
        constraints: [min: 1, max: 100]

      argument :association_offset, :integer, allow_nil?: false, default: 0, constraints: [min: 0]
      filter expr(number == ^arg(:number))

      prepare fn query, _context ->
        limit = Ash.Query.get_argument(query, :association_limit)
        offset = Ash.Query.get_argument(query, :association_offset)
        channel = Ash.Query.get_argument(query, :channel)

        packages =
          Tracker.Nixpkgs.ChangePackage
          |> Ash.Query.set_context(%{position_channel: channel})
          |> Ash.Query.load(:position)

        associations =
          [
            {:change_packages, packages, :package},
            {:change_files, Tracker.Nixpkgs.ChangeFile, :file},
            {:change_branches, Tracker.Nixpkgs.ChangeBranch,
             [channel_revision: revision_reference()]},
            {:source_backport_links, Tracker.Nixpkgs.BackportLink, :backport},
            {:target_backport_links, Tracker.Nixpkgs.BackportLink, :original}
          ]
          |> Enum.map(fn {name, resource, load} ->
            {name,
             resource
             |> Ash.Query.sort(id: :asc)
             |> Ash.Query.limit(limit)
             |> Ash.Query.offset(offset)
             |> Ash.Query.load(load)}
          end)

        Ash.Query.load(
          query,
          associations ++
            [
              :recorded_package_count,
              :recorded_file_count,
              :recorded_branch_count,
              :source_backport_count,
              :target_backport_count
            ]
        )
      end
    end

    read :dashboard_recent do
      prepare build(sort: [gh_updated_at: :desc_nils_last, number: :desc], limit: 7)
    end

    read :list do
      argument :search, :ci_string
      argument :base_ref, :string
      argument :channel_name, :string

      pagination do
        offset? true
        countable true
        default_limit 15
      end

      prepare fn query, _context ->
        search = query |> Ash.Query.get_argument(:search) |> to_string() |> String.trim()

        cond do
          # an all-digit search is a PR number: exact match, ignoring lens/base_ref
          search =~ ~r/^[0-9]{1,9}$/ ->
            Ash.Query.do_filter(query, Ash.Expr.expr(number == ^String.to_integer(search)))

          search == "" ->
            scope_list(query)

          true ->
            search
            |> String.split()
            |> Enum.reduce(
              scope_list(query),
              &Ash.Query.do_filter(&2, TrigramSearch.match(&1, [:title, :author]))
            )
            |> Ash.Query.sort([search_rank: {%{search: search}, :desc}], prepend?: true)
        end
      end
    end

    read :by_package do
      argument :package_id, :integer, allow_nil?: false
      argument :channel_name, :string
      argument :at, :utc_datetime

      pagination do
        offset? true
        countable true
        default_limit 10
      end

      prepare build(sort: [number: :desc])

      filter expr(
               exists(change_packages, package_id == ^arg(:package_id)) and
                 if not is_nil(^arg(:channel_name)) do
                   exists(
                     change_branches,
                     branch_name == ^arg(:channel_name) and
                       (is_nil(^arg(:at)) or channel_revision.released_at <= ^arg(:at))
                   )
                 else
                   true
                 end
             )
    end

    read :by_files do
      argument :file_ids, {:array, :integer}, allow_nil?: false
      argument :limit, :integer, default: 10

      prepare fn query, _ctx ->
        limit = Ash.Query.get_argument(query, :limit)
        Ash.Query.limit(query, limit)
      end

      prepare build(sort: [gh_updated_at: :desc_nils_last])
      filter expr(exists(change_files, file_id in ^arg(:file_ids)))
    end

    read :by_maintainer_github_id do
      argument :github_id, :integer, allow_nil?: false
      argument :channel_name, :string

      pagination do
        offset? true
        countable true
        default_limit 15
      end

      prepare build(sort: [number: :desc])

      filter expr(
               (author_github_id == ^arg(:github_id) or merged_by_github_id == ^arg(:github_id)) and
                 if not is_nil(^arg(:channel_name)) do
                   exists(change_branches, branch_name == ^arg(:channel_name))
                 else
                   true
                 end
             )
    end

    update :update_package_count do
      accept [:package_count]
    end

    update :update_processing_status do
      accept [:processing_status]
    end

    update :set_files_over_limit do
      accept [:files_over_limit]
    end

    update :set_node_id do
      accept [:node_id]
    end

    update :refresh_from_graphql do
      accept [
        :state,
        :base_ref,
        :head_ref,
        :head_sha,
        :title,
        :body,
        :labels,
        :gh_updated_at,
        :closed_at,
        :merged_at,
        :merge_commit_sha,
        :merged_by_github_id
      ]

      change set_attribute(:last_checked_at, &DateTime.utc_now/0)
    end

    update :touch_last_checked do
      change set_attribute(:last_checked_at, &DateTime.utc_now/0)
    end

    update :mark_dormant do
      accept []
      change set_attribute(:polling_status, :dormant)
    end

    update :mark_not_found do
      accept []
      change set_attribute(:polling_status, :not_found)
    end

    update :mark_backport_checked do
      accept [:backport_retry_at, :backport_gh_updated_at]
      change set_attribute(:backport_checked_at, &DateTime.utc_now/0)
    end

    read :backport_backlog do
      argument :exclude_numbers, {:array, :integer}, default: []
      argument :limit, :integer, default: 25

      prepare build(sort: [gh_updated_at: :desc_nils_last, number: :desc])

      prepare fn query, _context ->
        Ash.Query.limit(query, Ash.Query.get_argument(query, :limit))
      end

      filter expr(
               number not in ^arg(:exclude_numbers) and
                 (is_nil(backport_checked_at) or
                    is_nil(gh_updated_at) != is_nil(backport_gh_updated_at) or
                    gh_updated_at != backport_gh_updated_at or backport_retry_at <= now())
             )
    end

    read :backport_retry_backlog do
      argument :exclude_numbers, {:array, :integer}, default: []
      argument :limit, :integer, default: 25

      prepare build(sort: [backport_retry_at: :asc, number: :asc])

      prepare fn query, _context ->
        Ash.Query.limit(query, Ash.Query.get_argument(query, :limit))
      end

      filter expr(backport_retry_at <= now() and number not in ^arg(:exclude_numbers))
    end

    read :backport_historical_backlog do
      prepare build(sort: [gh_updated_at: :asc_nils_first, number: :asc], limit: 5)
      filter expr(is_nil(backport_checked_at))
    end

    read :by_numbers do
      argument :numbers, {:array, :integer}, allow_nil?: false
      filter expr(number in ^arg(:numbers))
    end

    read :stalest_unfinished do
      prepare build(
                sort: [last_checked_at: :asc_nils_first],
                limit: 100
              )

      filter expr(state in [:draft, :open] and not is_nil(node_id) and polling_status == :active)
    end

    read :merged_artifact_backlog do
      argument :in_flight, {:array, :integer}, allow_nil?: false

      prepare build(sort: [merged_at: :asc_nils_first, number: :asc], limit: 50)

      filter expr(
               state == :merged and
                 processing_status in [:pending, :failed] and
                 number not in ^arg(:in_flight)
             )
    end

    read :head_artifact_backlog do
      argument :in_flight, {:array, :integer}, allow_nil?: false

      prepare build(sort: [number: :asc], limit: 50)

      filter expr(
               state in [:open, :draft] and
                 processing_status in [:pending, :failed] and
                 number not in ^arg(:in_flight)
             )
    end

    read :in_flight_propagation do
      prepare build(sort: [merged_at: :desc_nils_last], load: [:change_branches])

      prepare fn query, _context ->
        Ash.Query.do_filter(query, __MODULE__.incomplete_propagation_filter())
      end

      filter expr(
               state == :merged and
                 not is_nil(merge_commit_sha) and
                 not is_nil(base_ref)
             )
    end

    read :for_channel_link do
      argument :branch_name, :string, allow_nil?: false

      prepare fn query, _ ->
        require Ash.Query

        branch_name = Ash.Query.get_argument(query, :branch_name)
        base_refs = [branch_name | Tracker.Nixpkgs.Propagation.ancestors_of(branch_name)]
        Ash.Query.filter(query, base_ref in ^base_refs)
      end

      filter expr(
               state == :merged and
                 not is_nil(merge_commit_sha) and
                 not exists(
                   change_branches,
                   branch_name == ^arg(:branch_name) and not is_nil(channel_revision_id)
                 )
             )
    end

    read :updated_since do
      argument :since, :utc_datetime, allow_nil?: false
      argument :states, {:array, :atom}, default: [:open, :draft, :merged]

      prepare build(select: [:number, :state], sort: [gh_updated_at: :asc])
      filter expr(gh_updated_at >= ^arg(:since) and state in ^arg(:states))
    end

    read :list_missing_node_ids do
      pagination do
        offset? true
        countable true
        default_limit 100
      end

      prepare build(sort: [number: :asc])
      filter expr(is_nil(node_id))
    end

    read :distinct_base_refs do
      prepare build(distinct: [:base_ref], select: [:base_ref], sort: [:base_ref])
    end

    read :preexisting_for_diff do
      argument :numbers, {:array, :integer}, allow_nil?: false

      prepare build(select: [:id, :number, :state, :head_sha, :base_ref, :polling_status])
      filter expr(number in ^arg(:numbers))
    end

    action :max_gh_updated_at, :utc_datetime do
      allow_nil? true

      run fn _input, _context ->
        Ash.max(__MODULE__, :gh_updated_at)
      end
    end

    action :max_number, :integer do
      allow_nil? true

      run fn _input, _context ->
        Ash.max(__MODULE__, :number)
      end
    end

    read :numbers_in_range do
      argument :lo, :integer, allow_nil?: false
      argument :hi, :integer, allow_nil?: false

      prepare build(select: [:number])
      filter expr(number >= ^arg(:lo) and number <= ^arg(:hi))
    end

    create :bulk_upsert do
      accept [
        :number,
        :node_id,
        :title,
        :body,
        :state,
        :author,
        :author_github_id,
        :merged_by_github_id,
        :url,
        :base_ref,
        :head_ref,
        :head_sha,
        :labels,
        :gh_created_at,
        :gh_updated_at,
        :last_checked_at,
        :closed_at,
        :merged_at,
        :merge_commit_sha,
        :processing_status
      ]

      upsert? true
      upsert_identity :unique_number

      upsert_fields [
        :node_id,
        :title,
        :body,
        :state,
        :author,
        :author_github_id,
        :merged_by_github_id,
        :url,
        :base_ref,
        :head_ref,
        :head_sha,
        :labels,
        :gh_created_at,
        :gh_updated_at,
        :last_checked_at,
        :closed_at,
        :merged_at,
        :merge_commit_sha,
        :processing_status,
        :updated_at
      ]
    end
  end

  policies do
    policy always() do
      access_type :strict
      authorize_unless action([:list_package_changes, :get_change_details, :list_recent_changes])
      authorize_if actor_present()
    end
  end

  pub_sub do
    module Phoenix.PubSub
    name Tracker.PubSub
    prefix "changes"

    publish :update_processing_status, "updated"
    publish :refresh_from_graphql, "updated"
  end

  attributes do
    integer_primary_key :id

    attribute :number, :integer do
      allow_nil? false
      public? true
    end

    attribute :node_id, :string, public?: true

    attribute :title, :string do
      allow_nil? false
      public? true
    end

    attribute :body, :string, public?: true
    attribute :backport_checked_at, :utc_datetime_usec, public?: true
    attribute :backport_retry_at, :utc_datetime_usec, public?: true
    attribute :backport_gh_updated_at, :utc_datetime, public?: true

    attribute :state, :atom do
      allow_nil? false
      public? true
      constraints one_of: [:draft, :open, :closed, :merged]
    end

    attribute :author, :string, public?: true
    attribute :author_github_id, :integer, public?: true
    attribute :merged_by_github_id, :integer, public?: true
    attribute :url, :string, public?: true
    attribute :base_ref, :string, public?: true
    attribute :head_ref, :string, public?: true
    attribute :head_sha, :string, public?: true
    attribute :labels, {:array, :string}, public?: true
    attribute :gh_created_at, :utc_datetime, public?: true
    attribute :gh_updated_at, :utc_datetime, public?: true
    attribute :last_checked_at, :utc_datetime_usec, public?: true
    attribute :closed_at, :utc_datetime, public?: true
    attribute :merged_at, :utc_datetime, public?: true
    attribute :merge_commit_sha, :string, public?: true
    attribute :package_count, :integer, public?: true, default: 0

    attribute :files_over_limit, :boolean do
      allow_nil? false
      public? true
      default false
    end

    attribute :processing_status, :atom,
      public?: true,
      default: :pending,
      constraints: [
        one_of: [
          :pending,
          :processed,
          :too_large,
          :base_ref_skipped,
          :artifact_expired,
          :no_workflow_run,
          :no_comparison_artifact,
          :failed,
          :failed_workflow_run
        ]
      ]

    attribute :polling_status, :atom,
      allow_nil?: false,
      public?: true,
      default: :active,
      constraints: [one_of: [:active, :dormant, :not_found]]

    timestamps()
  end

  relationships do
    has_many :change_packages, Tracker.Nixpkgs.ChangePackage
    has_many :change_branches, Tracker.Nixpkgs.ChangeBranch
    has_many :change_files, Tracker.Nixpkgs.ChangeFile
    has_many :reconstruction_jobs, Tracker.Nixpkgs.ReconstructionJob

    has_many :source_backport_links, Tracker.Nixpkgs.BackportLink do
      source_attribute :number
      destination_attribute :source_number
    end

    has_many :target_backport_links, Tracker.Nixpkgs.BackportLink do
      destination_attribute :backport_id
    end

    many_to_many :packages, Tracker.Nixpkgs.Package do
      through Tracker.Nixpkgs.ChangePackage
      source_attribute_on_join_resource :change_id
      destination_attribute_on_join_resource :package_id
    end

    many_to_many :files, Tracker.Nixpkgs.File do
      through Tracker.Nixpkgs.ChangeFile
      source_attribute_on_join_resource :change_id
      destination_attribute_on_join_resource :file_id
    end
  end

  calculations do
    calculate :search_rank,
              :float,
              expr(
                fragment(
                  "greatest(strict_word_similarity(?, ?), strict_word_similarity(?, ?))",
                  ^arg(:search),
                  title,
                  ^arg(:search),
                  author
                )
              ) do
      argument :search, :ci_string, allow_nil?: false
    end
  end

  aggregates do
    count :recorded_package_count, :change_packages, public?: true
    count :recorded_file_count, :change_files, public?: true
    count :recorded_branch_count, :change_branches, public?: true
    count :source_backport_count, :source_backport_links, public?: true
    count :target_backport_count, :target_backport_links, public?: true
  end

  identities do
    identity :unique_number, [:number]
    identity :unique_node_id, [:node_id], nils_distinct?: true
  end

  @insert_cols 26
  @max_rows div(65_535, @insert_cols)

  @doc """
  Builds the filter selecting Changes whose `ChangeBranch` rows do not yet
  cover their `base_ref` and every terminal channel reachable from it.

  The covered set differs per `base_ref` and comes from `Propagation`, which
  has no SQL equivalent, so the expression is an `or` over the `base_ref`
  values actually present. Anything not in the propagation graph produces no
  clause and is therefore excluded.
  """
  def incomplete_propagation_filter do
    __MODULE__.distinct_base_refs!()
    |> Enum.map(& &1.base_ref)
    |> Enum.filter(&(is_binary(&1) and Tracker.Nixpkgs.Propagation.valid_branch?(&1)))
    |> Enum.map(fn ref ->
      covered = [ref | Tracker.Nixpkgs.Propagation.terminal_channels(ref)]
      required = length(covered)

      Ash.Expr.expr(
        base_ref == ^ref and
          count(change_branches, query: [filter: branch_name in ^covered]) < ^required
      )
    end)
    |> Enum.reduce(Ash.Expr.expr(false), fn clause, acc ->
      Ash.Expr.expr(^acc or ^clause)
    end)
  end

  @doc """
  Marks every active, non-terminal Change whose `gh_updated_at` predates the
  given cutoff as `polling_status: :dormant`. Used by `ChangeRefreshWorker`
  to drop GitHub-side-quiet PRs out of the polling rotation; discovery will
  flip them back to `:active` if they show up again.
  """
  def mark_stale_dormant!(%DateTime{} = cutoff) do
    require Ash.Query

    __MODULE__
    |> Ash.Query.filter(
      state in [:draft, :open] and polling_status == :active and
        not is_nil(gh_updated_at) and gh_updated_at < ^cutoff
    )
    |> Ash.bulk_update!(:mark_dormant, %{}, strategy: :atomic, return_errors?: true)

    :ok
  end

  @doc """
  Bulk upsert changes using raw Ecto insert_all for performance.

  Returns a map of number => id.
  """
  def bulk_upsert_all(records) do
    now = DateTime.utc_now(:second)

    records
    |> Stream.map(fn record ->
      record
      |> Map.put(:inserted_at, now)
      |> Map.put(:updated_at, now)
      |> Map.update(:state, :open, &to_string/1)
      |> Map.put_new(:processing_status, "pending")
      |> Map.update!(:processing_status, &to_string/1)
      |> Map.put(:polling_status, "active")
    end)
    |> Stream.chunk_every(@max_rows)
    |> Enum.reduce(%{}, fn chunk, acc ->
      {_count, rows} =
        Tracker.Repo.insert_all(
          "changes",
          chunk,
          on_conflict:
            {:replace,
             [
               :node_id,
               :title,
               :body,
               :state,
               :author,
               :author_github_id,
               :merged_by_github_id,
               :url,
               :base_ref,
               :head_ref,
               :head_sha,
               :labels,
               :gh_created_at,
               :gh_updated_at,
               :last_checked_at,
               :closed_at,
               :merged_at,
               :merge_commit_sha,
               :polling_status,
               :updated_at
             ]},
          conflict_target: :number,
          returning: [:id, :number]
        )

      Map.merge(acc, Map.new(rows, fn %{id: id, number: number} -> {number, id} end))
    end)
  end

  defp scope_list(query) do
    query
    |> filter_base_ref(Ash.Query.get_argument(query, :base_ref))
    |> filter_channel(Ash.Query.get_argument(query, :channel_name))
  end

  defp filter_base_ref(query, ref) when ref in [nil, ""], do: query

  defp filter_base_ref(query, ref),
    do: Ash.Query.do_filter(query, Ash.Expr.expr(base_ref == ^ref))

  defp filter_channel(query, nil), do: query

  defp filter_channel(query, name),
    do: Ash.Query.do_filter(query, Ash.Expr.expr(exists(change_branches, branch_name == ^name)))
end
