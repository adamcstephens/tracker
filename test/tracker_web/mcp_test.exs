defmodule TrackerWeb.McpTest do
  use TrackerWeb.ConnCase, async: false

  alias Tracker.Accounts.{ApiToken, User}
  import Tracker.Fixtures
  alias Tracker.Ingestion.{IngestionRun, Pipeline}

  test "removing MCP access rejects previously issued API and OAuth credentials" do
    admin = service_account([:user, :admin])
    user = service_account([:user, :mcp])
    %{token: api_token} = ApiToken.issue!(user.id, %{}, actor: user)
    tokens = [api_token, oauth_token(user)]

    for token <- tokens do
      assert rpc(token, "tools/list", %{}).status == 200
    end

    User.set_mcp_access!(user, false, actor: admin)

    for token <- tokens do
      assert json_response(rpc(token, "tools/list", %{}), 403) == %{"error" => "forbidden"}
    end
  end

  test "OAuth credentials cannot authenticate to the worker API even with the worker role" do
    user = service_account([:user, :mcp, :reconstruction_worker])
    token = oauth_token(user)
    assert rpc(token, "tools/list", %{}).status == 200

    conn =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token)
      |> put_req_header("content-type", "application/vnd.api+json")
      |> post("/api/worker/json/reconstruction_jobs/claim")

    assert json_response(conn, 401) == %{"error" => "invalid_token"}
  end

  test "both bearer paths require an explicit MCP role even for admins" do
    for roles <- [[:user], [:user, :admin]] do
      user = service_account(roles)
      %{token: api_token} = ApiToken.issue!(user.id, %{}, actor: user)

      for token <- [api_token, oauth_token(user)] do
        conn = rpc(token, "tools/list", %{})
        assert json_response(conn, 403) == %{"error" => "forbidden"}
      end
    end
  end

  test "OAuth bearer preserves the user actor and exposes only permitted tools" do
    for roles <- [[:user, :mcp], [:user, :mcp, :admin]] do
      user = service_account(roles)
      token = oauth_token(user)
      conn = rpc(token, "tools/list", %{})
      tools = json_response(conn, 200)["result"]["tools"]

      assert Ash.PlugHelpers.get_actor(conn).id == user.id
      assert conn.assigns.current_user.id == user.id
      assert Enum.any?(tools, &(&1["name"] == "list_ingestion_runs")) == :admin in roles
      assert call_tool(token, "list_channel_heads", %{})["results"] == []
    end
  end

  test "OAuth bearer requires the exact MCP read scope" do
    user = service_account([:user, :mcp])

    for scope <- ["", "mcp:read:other"] do
      conn = rpc(oauth_token(user, scope: scope), "tools/list", %{})
      assert conn.status == 403
      assert [challenge] = get_resp_header(conn, "www-authenticate")
      assert challenge =~ ~s(error="insufficient_scope")
      assert challenge =~ ~s(scope="mcp:read")
    end
  end

  test "rejects expired, wrong-audience and invalid OAuth tokens with discovery" do
    user = service_account([:user, :mcp])

    for token <- [
          oauth_token(user, ttl: -3600),
          oauth_token(user, audience: TrackerWeb.Endpoint.url() <> "/other"),
          "invalid"
        ] do
      conn = rpc(token, "tools/list", %{})
      assert conn.status == 401
      assert_discovery_challenge(conn)
    end
  end

  test "rejects session tokens instead of treating them as OAuth credentials" do
    user = service_account([:user, :mcp])
    assert {:ok, token, _claims} = AshAuthentication.Jwt.token_for_user(user)
    assert rpc(token, "tools/list", %{}).status == 401
    assert rpc("trk_" <> token, "tools/list", %{}).status == 401
  end

  test "rejects duplicate authorization headers" do
    user = service_account([:user, :mcp])
    token = oauth_token(user)
    conn = build_conn()

    conn = %{
      conn
      | req_headers: [{"authorization", "Bearer " <> token}, {"authorization", "Bearer invalid"}]
    }

    conn = TrackerWeb.Plug.McpAuth.call(conn, TrackerWeb.Plug.McpAuth.init([]))
    assert conn.status == 401
    assert conn.halted
    assert_discovery_challenge(conn)
  end

  defp oauth_token(user, opts \\ []) do
    opts = Keyword.merge([sub: user.id, client_id: Ash.UUID.generate(), scope: "mcp:read"], opts)

    assert {:ok, token, _claims} =
             AshAuthentication.Oauth2Server.Jwt.mint(Tracker.Oauth2Server, opts)

    token
  end

  defp assert_discovery_challenge(conn) do
    assert [challenge] = get_resp_header(conn, "www-authenticate")

    assert challenge =~
             ~s(resource_metadata="#{TrackerWeb.Endpoint.url()}/.well-known/oauth-protected-resource/mcp")

    assert challenge =~ ~s(scope="mcp:read")
  end

  test "authenticated user initializes, discovers and calls channel tools" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)

    initialize =
      rpc(token, "initialize", %{
        protocolVersion: "2025-11-25",
        capabilities: %{},
        clientInfo: %{name: "tracker-test", version: "1"}
      })

    assert json_response(initialize, 200)["result"]["protocolVersion"] == "2025-11-25"

    tools = json_response(rpc(token, "tools/list", %{}), 200)["result"]["tools"]

    assert Enum.sort(Enum.map(tools, & &1["name"])) == [
             "get_change_details",
             "get_package_history",
             "list_channel_heads",
             "list_channel_revisions",
             "list_package_changes",
             "list_packages_by_position",
             "list_recent_changes"
           ]

    channel = channel!()
    revision = channel_revision!(channel)

    heads = call_tool(token, "list_channel_heads", %{})
    assert Enum.any?(heads["results"], &(&1["name"] == channel.name))

    revisions =
      call_tool(token, "list_channel_revisions", %{
        input: %{channel: channel.name, from: "2020-01-01T00:00:00Z", to: "2100-01-01T00:00:00Z"},
        limit: 2
      })

    assert Enum.map(revisions["results"], & &1["revision"]) == [revision.revision]
  end

  test "normal user cannot call the hidden ingestion tool directly" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)
    ingestion_run_with_private_pipeline!()

    response =
      rpc(token, "tools/call", %{
        name: "list_ingestion_runs",
        arguments: %{input: ingestion_window()}
      })

    assert %{"error" => %{"code" => -32_602, "message" => message}} =
             json_response(response, 200)

    assert message == "Tool not found: list_ingestion_runs"
    refute Map.has_key?(json_response(response, 200), "result")
    refute response.resp_body =~ "private-ingestion"
  end

  test "admin discovers and calls the ingestion tool" do
    admin = service_account([:user, :mcp, :admin])
    %{token: token} = ApiToken.issue!(admin.id, %{}, actor: admin)
    tools = json_response(rpc(token, "tools/list", %{}), 200)["result"]["tools"]

    assert Enum.sort(Enum.map(tools, & &1["name"])) == [
             "get_change_details",
             "get_package_history",
             "list_channel_heads",
             "list_channel_revisions",
             "list_ingestion_runs",
             "list_package_changes",
             "list_packages_by_position",
             "list_recent_changes"
           ]

    run = ingestion_run_with_private_pipeline!()

    runs = call_tool(token, "list_ingestion_runs", %{input: ingestion_window(), limit: 2})
    assert Enum.map(runs["results"], & &1["id"]) == [run.id]
    [result] = runs["results"]
    assert result["status"] == "running"

    assert result["pipeline_counts"] == %{
             "pending" => 0,
             "running" => 0,
             "completed" => 1,
             "failed" => 1,
             "stuck" => 0
           }

    assert [%{"status" => "failed", "failed_step" => "create_revision"} = pipeline] =
             result["unfinished_pipelines"]

    refute Map.has_key?(pipeline, "error")
    refute Map.has_key?(pipeline, "base_url")
    refute Jason.encode!(runs) =~ "private-ingestion"
  end

  defp ingestion_window do
    %{window_start: "2020-01-01T00:00:00Z", window_end: "2100-01-01T00:00:00Z"}
  end

  test "rejects invalid and revoked API tokens" do
    assert rpc("invalid", "tools/list", %{}).status == 401

    user = service_account([:user, :mcp])
    %{token: token, jti: jti} = ApiToken.issue!(user.id, %{}, actor: user)
    assert {:ok, _} = ApiToken.revoke(jti, actor: user)

    conn = rpc(token, "tools/list", %{})
    assert json_response(conn, 401) == %{"error" => "revoked"}
    assert_discovery_challenge(conn)
  end

  test "rejects anonymous MCP requests" do
    conn = rpc(nil, "tools/list", %{})

    assert conn.status == 401
    assert_discovery_challenge(conn)
  end

  test "rejects anonymous calls to package investigation tools" do
    for name <- [
          "get_package_history",
          "list_package_changes",
          "get_change_details",
          "list_recent_changes",
          "list_packages_by_position"
        ] do
      conn = rpc(nil, "tools/call", %{name: name, arguments: %{}})
      assert conn.status == 401
      assert_discovery_challenge(conn)
    end
  end

  test "package history exposes channel revision endpoints and both detail modes" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)
    package = package!("omp")
    channel = channel!()
    stable = channel!()
    first = channel_revision!(channel, %{released_at: ~U[2026-01-01 00:00:00Z]})
    apply_package_revision!(first, [{package, %{version: "19.1.1", description: "original"}}])
    target = channel_revision!(channel, %{released_at: ~U[2026-01-02 00:00:00Z]})
    apply_package_revision!(target, [{package, %{version: "19.3.3", description: "target"}}])
    metadata = channel_revision!(channel, %{released_at: ~U[2026-01-03 00:00:00Z]})
    apply_package_revision!(metadata, [{package, %{version: "19.3.3", description: "updated"}}])
    latest = channel_revision!(channel, %{released_at: ~U[2026-01-04 00:00:00Z]})
    apply_package_revision!(latest, [{package, %{version: "19.4.0", description: "latest"}}])
    stable_revision = channel_revision!(stable)
    apply_package_revision!(stable_revision, [{package, "19.1.1"}])

    versions =
      call_tool(token, "get_package_history", %{
        input: %{package: package.attribute, channel: channel.name, detail: "versions"},
        limit: 100
      })

    assert Enum.map(versions["results"], & &1["version"]) == ["19.4.0", "19.3.3", "19.1.1"]

    assert Enum.find(versions["results"], &(&1["version"] == "19.3.3"))["revision"] ==
             target.revision

    page =
      call_tool(token, "get_package_history", %{
        input: %{package: package.attribute, channel: channel.name, detail: "metadata"},
        limit: 1,
        offset: 1
      })

    assert [%{"revision" => revision, "description" => "updated", "version" => "19.3.3"}] =
             page["results"]

    assert revision == metadata.revision

    stable_history =
      call_tool(token, "get_package_history", %{
        input: %{package: package.attribute, channel: stable.name}
      })

    assert [%{"revision" => revision, "version" => "19.1.1"}] = stable_history["results"]
    assert revision == stable_revision.revision
  end

  test "change tools expose channel associations and bounded backport evidence" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)
    package = package!()
    other_package = package!()
    channel = channel!()
    other_channel = channel!()
    revision = channel_revision!(channel)

    revision =
      Tracker.Nixpkgs.ChannelRevision.record_summaries!(revision, %{
        package_summary: %Tracker.Nixpkgs.RevisionSummary{
          counts: %Tracker.Nixpkgs.RevisionComparison.Counts{added: 1, removed: 0, changed: 0}
        }
      })

    change = change!(nil, %{merge_commit_sha: "source-sha", processing_status: :processed})
    excluded = change!()
    backport = change!()

    for {pr, pkg} <- [{change, package}, {change, other_package}, {excluded, package}] do
      Tracker.Nixpkgs.ChangePackage.load!(%{change_id: pr.id, package_id: pkg.id, type: :changed})
    end

    change_branch!(change, channel.name, revision)
    apply_package_revision!(revision, [{package, %{version: "1", position: "pkgs/old.nix:5"}}])
    later = channel_revision!(channel, %{released_at: DateTime.add(revision.released_at, 60)})
    apply_package_revision!(later, [{package, %{version: "2", position: "pkgs/new.nix:6"}}])
    change_branch!(excluded, other_channel.name, channel_revision!(other_channel))

    Tracker.Nixpkgs.BackportLink.create!(%{
      source_number: change.number,
      backport_id: backport.id,
      confidence: :confirmed,
      evidence: ["explicit source PR reference"],
      source_status: :imported
    })

    changes =
      call_tool(token, "list_package_changes", %{
        input: %{package: package.attribute, channel: channel.name},
        limit: 1
      })

    assert [%{"number" => number, "merge_commit_sha" => "source-sha"} = row] = changes["results"]
    assert number == change.number
    assert row["processing_status"] == "processed"

    assert [%{"channel_revision" => %{"revision" => sha} = linked_revision}] =
             row["change_branches"]

    assert sha == revision.revision
    refute Map.has_key?(linked_revision, "package_summary")

    [details] =
      call_tool(token, "get_change_details", %{
        input: %{number: change.number, association_limit: 1}
      })

    assert details["number"] == change.number
    assert details["recorded_package_count"] == 2
    assert length(details["change_packages"]) == 1
    assert [%{"package" => %{"attribute" => attribute}}] = details["change_packages"]
    assert attribute in [package.attribute, other_package.attribute]
    assert details["source_backport_count"] == 1

    assert [%{"confidence" => "confirmed", "evidence" => ["explicit source PR reference"]}] =
             Enum.map(details["source_backport_links"], &Map.take(&1, ["confidence", "evidence"]))

    [next] =
      call_tool(token, "get_change_details", %{
        input: %{
          number: change.number,
          channel: channel.name,
          association_limit: 1,
          association_offset: 1
        }
      })

    assert [%{"package" => %{"attribute" => next_attribute}}] = next["change_packages"]
    assert next_attribute != attribute
    assert [next_package] = next["change_packages"]
    expected_position = if next_attribute == package.attribute, do: "pkgs/old.nix:5"
    assert next_package["position"] == expected_position

    [positioned] =
      call_tool(token, "get_change_details", %{
        input: %{number: change.number, channel: channel.name}
      })

    assert %{"position" => "pkgs/old.nix:5"} =
             Enum.find(
               positioned["change_packages"],
               &(&1["package"]["attribute"] == package.attribute)
             )

    missing =
      Enum.find(
        positioned["change_packages"],
        &(&1["package"]["attribute"] == other_package.attribute)
      )

    assert missing["position"] == nil

    [unlinked] =
      call_tool(token, "get_change_details", %{
        input: %{number: change.number, channel: other_channel.name, association_offset: 1}
      })

    assert [unlinked_package] = unlinked["change_packages"]
    assert unlinked_package["position"] == nil

    assert [] = call_tool(token, "get_change_details", %{input: %{number: 0}})

    assert next["source_backport_links"] == []
  end

  test "recent changes filter by creation window, base and state and return recorded counts" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)

    attrs = %{base_ref: "master", state: :open, gh_created_at: ~U[2026-01-01 00:00:00Z]}
    first = change!(nil, attrs)
    second = change!(nil, attrs)
    change!(nil, %{attrs | base_ref: "staging"})
    change!(nil, %{attrs | state: :closed})
    change!(nil, %{attrs | gh_created_at: ~U[2026-01-02 00:00:00Z]})

    Tracker.Nixpkgs.ChangePackage.load!(%{
      change_id: second.id,
      package_id: package!().id,
      type: :changed
    })

    page =
      call_tool(token, "list_recent_changes", %{
        input: %{
          base_ref: "master",
          state: "open",
          from: "2026-01-01T00:00:00Z",
          to: "2026-01-02T00:00:00Z"
        }
      })

    assert [latest, oldest] = page["results"]

    assert latest == %{
             "number" => second.number,
             "title" => second.title,
             "recorded_file_count" => 0,
             "recorded_package_count" => 1
           }

    assert oldest["number"] == first.number
  end

  test "position lookup is channel-scoped, current, literal and countable" do
    user = service_account([:user, :mcp])
    %{token: token} = ApiToken.issue!(user.id, %{}, actor: user)
    channel = channel!()
    other = channel!()
    alpha = package!("alpha")
    beta = package!("beta")
    excluded = package!("excluded")

    first = channel_revision!(channel)

    apply_package_revision!(first, [
      {alpha, %{version: "1", position: "pkgs/a_b/shared.nix:4"}},
      {beta, %{version: "1", position: "pkgs/a_b/shared.nix:19"}},
      {excluded, %{version: "1", position: "pkgs/a_b/shared.nix:4"}}
    ])

    later = channel_revision!(channel, %{released_at: DateTime.add(first.released_at, 60)})

    apply_package_revision!(later, [
      {excluded, %{version: "2", position: "pkgs/axb/shared.nix:4"}}
    ])

    apply_package_revision!(channel_revision!(other), [
      {excluded, %{version: "1", position: "pkgs/a_b/shared.nix:4"}}
    ])

    exact =
      call_tool(token, "list_packages_by_position", %{
        input: %{channel: channel.name, path: "pkgs/a_b/shared.nix"}
      })

    assert exact["count"] == 2
    assert Enum.map(exact["results"], & &1["attribute"]) == ["alpha", "beta"]

    prefix =
      call_tool(token, "list_packages_by_position", %{
        input: %{channel: channel.name, path: "pkgs/a_b/", match: "prefix"},
        limit: 1,
        offset: 1
      })

    assert prefix["count"] == 2
    assert [%{"attribute" => "beta"}] = prefix["results"]
  end

  defp ingestion_run_with_private_pipeline! do
    run = IngestionRun.create!(%{type: :cron_update, started_at: DateTime.utc_now()})
    channel = channel!()

    Pipeline.create!(%{
      channel_id: channel.id,
      revision: "mcp-revision",
      base_url: "https://private-ingestion.example/secret",
      released_at: DateTime.utc_now(),
      active_steps: [:create_revision],
      sequence: 0,
      ingestion_run_id: run.id
    })
    |> Pipeline.mark_failed!(:create_revision, "private-ingestion-error")

    Pipeline.create!(%{
      channel_id: channel.id,
      revision: "completed-revision",
      base_url: "https://private-ingestion.example/complete",
      released_at: DateTime.utc_now(),
      active_steps: [],
      sequence: 1,
      ingestion_run_id: run.id
    })
    |> Pipeline.mark_completed!()

    run
  end

  defp service_account(roles) do
    User.create_service_account!(
      "mcp-#{System.unique_integer([:positive])}",
      roles,
      authorize?: false
    )
  end

  defp call_tool(token, name, arguments) do
    body = json_response(rpc(token, "tools/call", %{name: name, arguments: arguments}), 200)
    assert %{"result" => %{"isError" => false, "content" => [%{"text" => text}]}} = body
    Jason.decode!(text)
  end

  defp rpc(token, method, params) do
    conn =
      build_conn()
      |> put_req_header("accept", "application/json, text/event-stream")
      |> put_req_header("content-type", "application/json")

    conn = if token, do: put_req_header(conn, "authorization", "Bearer " <> token), else: conn

    post(conn, "/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: method, params: params}))
  end
end
