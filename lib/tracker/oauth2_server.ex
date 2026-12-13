defmodule Tracker.Oauth2Server do
  @moduledoc "OAuth 2.1 authorization server for the read-only MCP resource."

  use AshAuthentication.Oauth2Server,
    otp_app: :tracker,
    user_resource: Tracker.Accounts.User,
    issuer_url: &__MODULE__.endpoint_url/2,
    resource_url: &__MODULE__.endpoint_url/2,
    signing_secret: {Tracker.Secrets, []},
    client_resource: Tracker.Accounts.OAuthClient,
    authorization_code_resource: Tracker.Accounts.OAuthAuthorizationCode,
    refresh_token_resource: Tracker.Accounts.OAuthRefreshToken,
    consent_resource: Tracker.Accounts.OAuthConsent,
    scopes: ["mcp:read"],
    dcr_enabled?: true,
    cimd_enabled?: false,
    sign_in_path: "/sign-in"

  def endpoint_url([:issuer_url], _server), do: TrackerWeb.Endpoint.url()
  def endpoint_url([:resource_url], _server), do: TrackerWeb.Endpoint.url() <> "/mcp"
end
