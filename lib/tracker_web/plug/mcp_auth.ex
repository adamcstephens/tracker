defmodule TrackerWeb.Plug.McpAuth do
  @moduledoc """
  Authenticates MCP requests with existing API tokens or OAuth access tokens.

  API tokens retain their purpose and revocation checks. OAuth credentials must
  target the MCP resource and grant `mcp:read`. Both paths require the user's
  explicit `:mcp` role; other user roles still govern individual tools.
  Both paths set the Ash actor and current user and advertise OAuth discovery
  when authentication fails.
  """
  @behaviour Plug

  import Plug.Conn

  alias AshAuthentication.Phoenix.Oauth2Server.{BearerPlug, Errors, RequireScopePlug}
  alias TrackerWeb.Plug.{BearerAuth, RequireRole}

  @token_prefix Tracker.Accounts.ApiToken.token_prefix()

  @impl Plug
  def init(_opts) do
    opts = [oauth2_server: Tracker.Oauth2Server, scope: "mcp:read"]

    [
      api: BearerAuth.init(purpose: "api"),
      oauth: BearerPlug.init(opts),
      scope: RequireScopePlug.init(opts),
      role: RequireRole.init(role: :mcp)
    ]
  end

  @impl Plug
  def call(%Plug.Conn{} = conn, opts) do
    case get_req_header(conn, "authorization") do
      ["Bearer " <> @token_prefix <> _token] -> authenticate_api(conn, opts)
      [_, _ | _] -> authenticate_api(conn, opts)
      _ -> authenticate_oauth(conn, opts)
    end
    |> require_role(opts[:role])
  end

  defp authenticate_api(%Plug.Conn{} = conn, opts) do
    conn
    |> register_before_send(fn conn ->
      if conn.status == 401 do
        challenge =
          Errors.bearer_challenge([
            {"resource_metadata", Errors.resource_metadata_url(Tracker.Oauth2Server)},
            {"scope", "mcp:read"}
          ])

        put_resp_header(conn, "www-authenticate", challenge)
      else
        conn
      end
    end)
    |> BearerAuth.call(opts[:api])
    |> set_api_actor()
  end

  defp set_api_actor(%Plug.Conn{halted: true} = conn), do: conn

  defp set_api_actor(%Plug.Conn{} = conn) do
    Ash.PlugHelpers.set_actor(conn, conn.assigns.current_user)
  end

  defp authenticate_oauth(%Plug.Conn{} = conn, opts) do
    conn
    |> BearerPlug.call(opts[:oauth])
    |> require_scope(opts[:scope])
  end

  defp require_scope(%Plug.Conn{halted: true} = conn, _opts), do: conn

  defp require_scope(%Plug.Conn{} = conn, opts) do
    conn
    |> RequireScopePlug.call(opts)
    |> assign(:current_user, Ash.PlugHelpers.get_actor(conn))
  end

  defp require_role(%Plug.Conn{halted: true} = conn, _opts), do: conn
  defp require_role(%Plug.Conn{} = conn, opts), do: RequireRole.call(conn, opts)
end
