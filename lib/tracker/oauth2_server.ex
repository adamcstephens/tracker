defmodule Tracker.Oauth2Server do
  @moduledoc "OAuth 2.1 authorization server for the read-only MCP resource."

  use AshAuthentication.Oauth2Server,
    otp_app: :tracker,
    user_resource: Tracker.Accounts.User,
    issuer_url: {Tracker.Secrets, []},
    resource_url: {Tracker.Secrets, []},
    signing_secret: {Tracker.Secrets, []},
    client_resource: Tracker.Accounts.OAuthClient,
    authorization_code_resource: Tracker.Accounts.OAuthAuthorizationCode,
    refresh_token_resource: Tracker.Accounts.OAuthRefreshToken,
    consent_resource: Tracker.Accounts.OAuthConsent,
    scopes: ["mcp:read"],
    dcr_enabled?: true,
    cimd_enabled?: false,
    sign_in_path: "/sign-in"
end
