defmodule Tracker.Accounts.OAuthLifecycleTest do
  use Tracker.DataCase, async: true

  alias AshAuthentication.Oauth2Server.{Authorize, Jwt, Register, Token}
  alias Tracker.Accounts.User
  alias Tracker.Oauth2Server, as: Server

  test "dedicated signing key and endpoint-derived resource configuration" do
    assert Server.issuer_url() == TrackerWeb.Endpoint.url()
    assert Server.resource_url() == TrackerWeb.Endpoint.url() <> "/mcp"
    assert Server.scopes() == ["mcp:read"]
    assert Server.dcr_enabled?()
    refute Server.cimd_enabled?()
    assert byte_size(Server.signing_secret()) >= 32
    refute Server.signing_secret() == Application.fetch_env!(:tracker, :token_signing_secret)
  end

  test "PKCE code exchange, one-shot consumption, rotation and chain revocation" do
    user =
      User
      |> Ash.Changeset.for_create(:register_with_github,
        user_info: %{"id" => System.unique_integer([:positive]), "login" => "oauth-user"},
        oauth_tokens: %{"access_token" => "github-token"}
      )
      |> Ash.create!(authorize?: false)

    assert {:ok, client, _metadata} =
             Register.register(Server, %{
               "client_name" => "MCP test",
               "redirect_uris" => ["http://127.0.0.1:8765/callback"],
               "grant_types" => ["authorization_code", "refresh_token"],
               "response_types" => ["code"],
               "token_endpoint_auth_method" => "none"
             })

    verifier = Base.url_encode64(:crypto.strong_rand_bytes(32), padding: false)
    challenge = Base.url_encode64(:crypto.hash(:sha256, verifier), padding: false)

    assert {:ok, validated} =
             Authorize.validate_request(Server, %{
               "client_id" => client.id,
               "redirect_uri" => "http://127.0.0.1:8765/callback",
               "response_type" => "code",
               "scope" => "mcp:read",
               "resource" => Server.resource_url(),
               "code_challenge" => challenge,
               "code_challenge_method" => "S256"
             })

    refute Authorize.consented?(Server, user, client, "mcp:read")
    Authorize.grant_consent!(Server, user, client, "mcp:read")
    assert Authorize.consented?(Server, user, client, "mcp:read")
    code = Authorize.issue_code!(Server, user, validated)

    params = %{
      "client_id" => client.id,
      "code" => code.id,
      "code_verifier" => verifier,
      "redirect_uri" => validated.redirect_uri,
      "resource" => Server.resource_url()
    }

    assert {:error, _} =
             Token.exchange_authorization_code(
               Server,
               Map.put(params, "code_verifier", String.duplicate("x", 43))
             )

    assert {:error, _} =
             Token.exchange_authorization_code(
               Server,
               Map.put(params, "resource", Server.issuer_url() <> "/other")
             )

    assert {:error, _} =
             Token.exchange_authorization_code(
               Server,
               Map.put(params, "redirect_uri", "http://127.0.0.1:8765/other")
             )

    assert {:ok, tokens} = Token.exchange_authorization_code(Server, params)
    assert {:ok, claims} = Jwt.verify(Server, tokens.access_token)
    assert claims["sub"] == user.id
    assert claims["aud"] == Server.resource_url()
    assert claims["scope"] == "mcp:read"
    assert {:error, _} = Token.exchange_authorization_code(Server, params)

    refresh = %{
      "client_id" => client.id,
      "refresh_token" => tokens.refresh_token,
      "resource" => Server.resource_url()
    }

    assert {:ok, rotated} = Token.exchange_refresh_token(Server, refresh)
    refute rotated.refresh_token == tokens.refresh_token
    assert {:error, _} = Token.exchange_refresh_token(Server, refresh)

    assert {:error, _} =
             Token.exchange_refresh_token(
               Server,
               Map.put(refresh, "refresh_token", rotated.refresh_token)
             )

    second_code = Authorize.issue_code!(Server, user, validated)

    assert {:ok, second_tokens} =
             Token.exchange_authorization_code(Server, Map.put(params, "code", second_code.id))

    assert :ok =
             Token.revoke(Server, %{
               "client_id" => client.id,
               "token" => second_tokens.refresh_token
             })

    assert {:error, _} =
             Token.exchange_refresh_token(
               Server,
               Map.put(refresh, "refresh_token", second_tokens.refresh_token)
             )
  end
end
