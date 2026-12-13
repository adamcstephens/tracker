defmodule TrackerWeb.OauthFlowTest do
  use TrackerWeb.ConnCase, async: false

  import Tracker.Fixtures

  @redirect_uri "http://127.0.0.1:4567/callback"
  @verifier String.duplicate("a", 43)

  test "publishes public discovery and permits public client registration" do
    issuer = TrackerWeb.Endpoint.url()

    metadata =
      build_conn() |> get("/.well-known/oauth-authorization-server") |> json_response(200)

    assert metadata["issuer"] == issuer
    assert metadata["authorization_endpoint"] == issuer <> "/oauth/authorize"
    assert metadata["token_endpoint"] == issuer <> "/oauth/token"
    assert metadata["registration_endpoint"] == issuer <> "/oauth/register"
    assert metadata["code_challenge_methods_supported"] == ["S256"]
    refute metadata["client_id_metadata_document_supported"]

    resource =
      build_conn() |> get("/.well-known/oauth-protected-resource/mcp") |> json_response(200)

    assert resource["resource"] == issuer <> "/mcp"
    assert resource["authorization_servers"] == [issuer]
    assert resource["scopes_supported"] == ["mcp:read"]
    assert register_client()["token_endpoint_auth_method"] == "none"
    assert build_conn() |> post("/.well-known/register", %{}) |> response(404) == ""
  end

  test "GitHub callback returns to authorization, consent issues a PKCE code, and the token calls MCP" do
    client = register_client()
    path = authorize_path(client)
    anonymous = get(build_conn(), path)
    assert URI.parse(redirected_to(anonymous)).path == "/sign-in"
    assert get_session(anonymous, :return_to) == path

    user = mcp_user!()

    signed_in =
      anonymous
      |> recycle()
      |> Plug.Test.init_test_session(get_session(anonymous))
      |> Phoenix.Controller.fetch_flash([])
      |> TrackerWeb.AuthController.success({:github, :callback}, user, nil)

    assert redirected_to(signed_in) == path

    consent =
      signed_in
      |> recycle()
      |> Plug.Test.init_test_session(get_session(signed_in))
      |> get(path)

    assert html_response(consent, 200) =~ "mcp:read"
    assert get_resp_header(consent, "x-frame-options") == ["DENY"]
    params = consent_params(consent)

    approved =
      consent |> recycle() |> post("/oauth/authorize", Map.put(params, "action", "approve"))

    authorization =
      approved |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    assert authorization["state"] == "client-state"
    assert authorization["iss"] == TrackerWeb.Endpoint.url()

    token_params = %{
      "grant_type" => "authorization_code",
      "client_id" => client["client_id"],
      "code" => authorization["code"],
      "redirect_uri" => @redirect_uri,
      "code_verifier" => @verifier,
      "resource" => TrackerWeb.Endpoint.url() <> "/mcp"
    }

    token = token_request(token_params) |> json_response(200)
    assert token["scope"] == "mcp:read"
    assert token["token_type"] == "Bearer"
    assert is_binary(token["refresh_token"])

    result =
      build_conn()
      |> put_req_header("authorization", "Bearer " <> token["access_token"])
      |> put_req_header("content-type", "application/json")
      |> post("/mcp", Jason.encode!(%{jsonrpc: "2.0", id: 1, method: "tools/list", params: %{}}))
      |> json_response(200)

    assert Enum.any?(result["result"]["tools"], &(&1["name"] == "list_channel_heads"))
    refute Enum.any?(result["result"]["tools"], &(&1["name"] == "list_ingestion_runs"))

    assert token_request(token_params) |> json_response(400) |> Map.fetch!("error") ==
             "invalid_grant"
  end

  test "token exchange rejects a wrong PKCE verifier" do
    client = register_client()
    consent = signed_in_conn() |> get(authorize_path(client))
    params = consent_params(consent) |> Map.put("action", "approve")
    approved = consent |> recycle() |> post("/oauth/authorize", params)
    query = approved |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()

    response =
      token_request(%{
        "grant_type" => "authorization_code",
        "client_id" => client["client_id"],
        "code" => query["code"],
        "redirect_uri" => @redirect_uri,
        "code_verifier" => String.duplicate("b", 43),
        "resource" => TrackerWeb.Endpoint.url() <> "/mcp"
      })

    assert json_response(response, 400)["error"] == "invalid_grant"
  end

  test "denial returns access_denied without an authorization code" do
    client = register_client()
    consent = signed_in_conn() |> get(authorize_path(client))
    params = consent_params(consent) |> Map.put("action", "deny")
    denied = consent |> recycle() |> post("/oauth/authorize", params)
    query = denied |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["error"] == "access_denied"
    assert query["state"] == "client-state"
    refute Map.has_key?(query, "code")
  end

  test "authorization rejects an unregistered redirect and missing PKCE" do
    client = register_client()
    invalid = authorize_path(client, %{"redirect_uri" => "https://attacker.example/callback"})
    conn = signed_in_conn() |> get(invalid)
    assert conn.status == 400
    assert get_resp_header(conn, "location") == []

    missing_pkce = authorize_path(client, %{"code_challenge" => ""})
    conn = signed_in_conn() |> get(missing_pkce)
    query = conn |> redirected_to() |> URI.parse() |> Map.fetch!(:query) |> URI.decode_query()
    assert query["error"] == "invalid_request"
  end

  test "users without the MCP role cannot view or submit consent" do
    client = register_client()
    conn = signed_in_conn(register_user!())
    assert conn |> get(authorize_path(client)) |> redirected_to() == "/"
    assert conn |> post("/oauth/authorize", %{"action" => "approve"}) |> redirected_to() == "/"
  end

  test "consent rejects missing CSRF and tampered sealed request" do
    client = register_client()
    consent = signed_in_conn() |> get(authorize_path(client))
    params = consent_params(consent)

    assert_raise Plug.CSRFProtection.InvalidCSRFTokenError, fn ->
      consent
      |> recycle()
      |> put_private(:plug_skip_csrf_protection, false)
      |> post(
        "/oauth/authorize",
        Map.delete(params, "_csrf_token") |> Map.put("action", "approve")
      )
    end

    tampered = Map.merge(params, %{"action" => "approve", "consent_request" => "tampered"})
    conn = consent |> recycle() |> post("/oauth/authorize", tampered)
    assert json_response(conn, 400)["error"] == "invalid_request"
  end

  defp register_client do
    build_conn()
    |> put_req_header("content-type", "application/json")
    |> post(
      "/oauth/register",
      Jason.encode!(%{
        client_name: "Tracker MCP test",
        redirect_uris: [@redirect_uri],
        token_endpoint_auth_method: "none",
        grant_types: ["authorization_code", "refresh_token"],
        response_types: ["code"],
        scope: "mcp:read"
      })
    )
    |> json_response(201)
  end

  defp authorize_path(client, overrides \\ %{}) do
    params = %{
      "client_id" => client["client_id"],
      "redirect_uri" => @redirect_uri,
      "response_type" => "code",
      "scope" => "mcp:read",
      "state" => "client-state",
      "resource" => TrackerWeb.Endpoint.url() <> "/mcp",
      "code_challenge_method" => "S256",
      "code_challenge" => :crypto.hash(:sha256, @verifier) |> Base.url_encode64(padding: false)
    }

    "/oauth/authorize?" <> URI.encode_query(Map.merge(params, overrides))
  end

  defp signed_in_conn(user \\ mcp_user!()) do
    build_conn()
    |> Plug.Test.init_test_session(%{})
    |> AshAuthentication.Plug.Helpers.store_in_session(user)
  end

  defp mcp_user! do
    id = System.unique_integer([:positive])

    Tracker.Accounts.User
    |> Ash.Changeset.for_create(:register_with_github,
      user_info: %{"id" => id, "login" => "mcp_user_#{id}"},
      oauth_tokens: %{"access_token" => "tok"}
    )
    |> Ash.Changeset.force_change_attribute(:roles, [:user, :mcp])
    |> Ash.create!(authorize?: false)
  end

  defp consent_params(conn) do
    conn
    |> html_response(200)
    |> Floki.parse_document!()
    |> Floki.find("input[type=hidden]")
    |> Map.new(fn input ->
      {[name], [value]} = {Floki.attribute(input, "name"), Floki.attribute(input, "value")}
      {name, value}
    end)
  end

  defp token_request(params) do
    build_conn()
    |> put_req_header("content-type", "application/x-www-form-urlencoded")
    |> post("/oauth/token", URI.encode_query(params))
  end
end
