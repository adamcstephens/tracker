import Config

# config/runtime.exs is executed for all environments, including
# during releases. It is executed after compilation and before the
# system starts, so it is typically used to load production configuration
# and secrets from environment variables or elsewhere. Do not define
# any compile-time configuration in here, as it won't be applied.
# The block below contains prod specific runtime configuration.

get_secret = fn name ->
  case System.get_env(name <> "_FILE") do
    nil -> System.get_env(name)
    path -> path |> File.read!() |> String.trim_trailing("\n") |> String.trim_trailing("\r")
  end
end

fetch_secret! = fn name ->
  get_secret.(name) || System.fetch_env!(name)
end

offline =
  case System.get_env("TRACKER_OFFLINE") do
    nil -> config_env() == :dev
    "true" -> true
    "false" -> false
    value -> raise "TRACKER_OFFLINE must be true or false, got: #{inspect(value)}"
  end

config :tracker, :offline, offline

config :zoneinfo, tzpath: System.get_env("TZDIR", "/usr/share/zoneinfo")

req_defaults = [plugins: [Tracker.HTTPRequestLogging]]

req_defaults =
  if proxy_url = System.get_env("https_proxy") do
    proxy_uri = URI.new!(proxy_url)

    scheme =
      case proxy_uri.scheme do
        "http" -> :http
        "https" -> :https
      end

    proxy = {scheme, proxy_uri.host, proxy_uri.port, []}

    connect_options =
      case proxy_uri.userinfo do
        nil ->
          [proxy: proxy]

        userinfo ->
          credentials = URI.decode(userinfo)

          [
            proxy: proxy,
            proxy_headers: [{"proxy-authorization", "Basic " <> Base.encode64(credentials)}]
          ]
      end

    default_options = Keyword.put(req_defaults, :connect_options, connect_options)

    case System.get_env("no_proxy") do
      nil ->
        default_options

      no_proxy ->
        default_options
        |> Keyword.update!(:plugins, &(&1 ++ [Tracker.HTTPProxy]))
        |> Keyword.put(:no_proxy, Tracker.HTTPProxy.parse_no_proxy(no_proxy))
    end
  else
    req_defaults
  end

config :req, default_options: req_defaults

if connect_options = req_defaults[:connect_options] do
  exclusions = req_defaults[:no_proxy] || []

  pools =
    Map.new(["https://github.com", "https://api.github.com"], fn origin ->
      options = Tracker.HTTPProxy.connect_options(URI.new!(origin), connect_options, exclusions)
      {origin, [conn_opts: options]}
    end)

  config :tracker, Tracker.Finch, pools: pools

  config :ash_authentication, :http_adapter, {Assent.HTTPAdapter.Finch, supervisor: Tracker.Finch}
end

# ## Using releases
#
# If you use `mix release`, you need to explicitly enable the server
# by passing the PHX_SERVER=true when you start it:
#
#     PHX_SERVER=true bin/tracker start
#
# Alternatively, you can use `mix phx.gen.release` to generate a `bin/server`
# script that automatically sets the env var above.
if System.get_env("PHX_SERVER") do
  config :tracker, TrackerWeb.Endpoint, server: true
end

if path = System.get_env("NIXPKGS_GIT_PATH") do
  config :tracker, Tracker.GitServer, path: path
end

if managed_path = System.get_env("NIXPKGS_GIT_MANAGED_PATH") do
  config :tracker, Tracker.GitServer, managed_path: managed_path
end

if offline do
  config :nostrum, token: nil
  config :tracker, Tracker.GitServer, github_enabled: false
else
  if token = get_secret.("TRACKER_DISCORD_TOKEN") do
    config :nostrum, token: token
  end
end

if token = get_secret.("TRACKER_METRICS_TOKEN") do
  config :tracker, :metrics_token, token
end

if offline do
  config :tracker, :s3_cache, nil
  config :tracker, :github_s3_cache, nil
end

if not offline and System.get_env("TRACKER_S3_BUCKET") do
  s3_opts = [
    bucket: System.fetch_env!("TRACKER_S3_BUCKET"),
    access_key_id: fetch_secret!.("TRACKER_S3_ACCESS_KEY"),
    secret_access_key: fetch_secret!.("TRACKER_S3_SECRET_KEY"),
    endpoint: System.fetch_env!("TRACKER_S3_ENDPOINT"),
    region: System.fetch_env!("TRACKER_S3_REGION")
  ]

  config :tracker, :s3_cache, s3_opts
  config :tracker, :github_s3_cache, s3_opts
end

github_enabled =
  case System.get_env("TRACKER_GITHUB_ENABLED") do
    nil -> config_env() != :dev
    "true" -> true
    "false" -> false
    value -> raise "TRACKER_GITHUB_ENABLED must be true or false, got: #{inspect(value)}"
  end

github_enabled = github_enabled and not offline

config :tracker, :github_enabled, github_enabled

if config_env() != :test and github_enabled do
  github_client_id = System.fetch_env!("TRACKER_GITHUB_CLIENT_ID")

  github_client_secret =
    System.fetch_env!("TRACKER_GITHUB_CLIENT_SECRET_FILE") |> File.read!() |> String.trim()

  github_app_id = System.fetch_env!("TRACKER_GITHUB_APP_ID") |> String.to_integer()

  github_app_private_key =
    System.fetch_env!("TRACKER_GITHUB_APP_PRIVATE_KEY_FILE") |> File.read!() |> String.trim()

  github_installation_id =
    System.fetch_env!("TRACKER_GITHUB_INSTALLATION_ID") |> String.to_integer()

  config :tracker,
    github: [
      client_id: github_client_id,
      client_secret: github_client_secret,
      redirect_uri: System.fetch_env!("TRACKER_GITHUB_REDIRECT_URI"),
      installation_id: github_installation_id,
      app_id: github_app_id,
      app_private_key: github_app_private_key
    ]
end

if config_env() == :prod do
  database_url =
    get_secret.("DATABASE_URL") ||
      raise """
      environment variable DATABASE_URL is missing.
      For example: ecto://USER:PASS@HOST/DATABASE
      """

  maybe_ipv6 = if System.get_env("ECTO_IPV6") in ~w(true 1), do: [:inet6], else: []

  config :tracker, Tracker.Repo,
    # ssl: true,
    url: database_url,
    pool_size: String.to_integer(System.get_env("POOL_SIZE") || "10"),
    socket_options: maybe_ipv6

  # The secret key base is used to sign/encrypt cookies and other secrets.
  # A default value is used in config/dev.exs and config/test.exs but you
  # want to use a different value for prod and you most likely don't want
  # to check this value into version control, so we use an environment
  # variable instead.
  secret_key_base =
    get_secret.("SECRET_KEY_BASE") ||
      raise """
      environment variable SECRET_KEY_BASE is missing.
      You can generate one by calling: mix phx.gen.secret
      """

  host = System.get_env("PHX_HOST") || "example.com"
  port = String.to_integer(System.get_env("PORT") || "6950")
  {:ok, ip} = System.get_env("PHX_IP", "::") |> String.to_charlist() |> :inet.parse_address()

  config :tracker, TrackerWeb.Endpoint,
    url: [host: host, port: 443, scheme: "https"],
    http: [
      ip: ip,
      port: port
    ],
    secret_key_base: secret_key_base

  config :tracker,
    token_signing_secret: fetch_secret!.("TOKEN_SIGNING_SECRET")

  # ## SSL Support
  #
  # To get SSL working, you will need to add the `https` key
  # to your endpoint configuration:
  #
  #     config :tracker, TrackerWeb.Endpoint,
  #       https: [
  #         ...,
  #         port: 443,
  #         cipher_suite: :strong,
  #         keyfile: System.get_env("SOME_APP_SSL_KEY_PATH"),
  #         certfile: System.get_env("SOME_APP_SSL_CERT_PATH")
  #       ]
  #
  # The `cipher_suite` is set to `:strong` to support only the
  # latest and more secure SSL ciphers. This means old browsers
  # and clients may not be supported. You can set it to
  # `:compatible` for wider support.
  #
  # `:keyfile` and `:certfile` expect an absolute path to the key
  # and cert in disk or a relative path inside priv, for example
  # "priv/ssl/server.key". For all supported SSL configuration
  # options, see https://hexdocs.pm/plug/Plug.SSL.html#configure/1
  #
  # We also recommend setting `force_ssl` in your config/prod.exs,
  # ensuring no data is ever sent via http, always redirecting to https:
  #
  #     config :tracker, TrackerWeb.Endpoint,
  #       force_ssl: [hsts: true]
  #
  # Check `Plug.SSL` for all available options in `force_ssl`.

  # ## Configuring the mailer
  #
  # In production you need to configure the mailer to use a different adapter.
  # Also, you may need to configure the Swoosh API client of your choice if you
  # are not using SMTP. Here is an example of the configuration:
  #
  #     config :tracker, Tracker.Mailer,
  #       adapter: Swoosh.Adapters.Mailgun,
  #       api_key: System.get_env("MAILGUN_API_KEY"),
  #       domain: System.get_env("MAILGUN_DOMAIN")
  #
  # For this example you need include a HTTP client required by Swoosh API client.
  # Swoosh supports Hackney and Finch out of the box:
  #
  #     config :swoosh, :api_client, Swoosh.ApiClient.Hackney
  #
  # See https://hexdocs.pm/swoosh/Swoosh.html#module-installation for details.
end
