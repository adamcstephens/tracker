defmodule Tracker.ApplicationTest do
  use ExUnit.Case, async: false

  setup do
    original_token = Application.fetch_env(:nostrum, :token)
    original_offline = Application.fetch_env(:tracker, :offline)
    Application.put_env(:tracker, :offline, false)

    on_exit(fn ->
      case original_token do
        {:ok, token} -> Application.put_env(:nostrum, :token, token)
        :error -> Application.delete_env(:nostrum, :token)
      end

      case original_offline do
        {:ok, offline} -> Application.put_env(:tracker, :offline, offline)
        :error -> Application.delete_env(:tracker, :offline)
      end
    end)
  end

  test "includes Nostrum with its runtime dependencies" do
    assert :nostrum in Keyword.get(Tracker.MixProject.application(), :included_applications, [])

    assert {:nostrum, _requirement} =
             List.keyfind(Tracker.MixProject.project()[:deps], :nostrum, 0)
  end

  test "starts Discord with the configured Nostrum token" do
    Application.put_env(:nostrum, :token, "configured-token")

    assert Tracker.Application.discord_children() == [
             Nostrum.Application,
             Tracker.Discord.Consumer
           ]
  end

  test "does not start Discord without a token" do
    Application.delete_env(:nostrum, :token)

    assert Tracker.Application.discord_children() == []
  end

  test "does not start Discord with an empty token" do
    Application.put_env(:nostrum, :token, "")

    assert Tracker.Application.discord_children() == []
  end

  test "offline runtime disables Discord even with a configured token" do
    Application.put_env(:tracker, :offline, true)
    Application.put_env(:nostrum, :token, "inherited-token")

    assert Tracker.Application.discord_children() == []
  end

  test "offline runtime removes every queue and plugin after AshOban expansion" do
    Application.put_env(:tracker, :offline, true)

    config =
      Application.fetch_env!(:tracker, :ash_domains)
      |> AshOban.config(Application.fetch_env!(:tracker, Oban))
      |> Tracker.Application.oban_config()

    assert config[:queues] == []
    assert config[:plugins] == []
    assert config[:repo] == Tracker.Repo
    assert config[:testing] == :manual
  end
end
