defmodule Tracker.Accounts.UserTest do
  use Tracker.DataCase, async: true

  alias Tracker.Accounts.User

  describe "has_role?/2" do
    test "returns true when role is present" do
      user = %User{roles: [:user, :admin]}

      assert User.has_role?(user, :user)
      assert User.has_role?(user, :admin)
    end

    test "returns false when role is absent" do
      user = %User{roles: [:user]}

      refute User.has_role?(user, :admin)
      refute User.has_role?(user, :maintainer)
    end

    test "accepts :reconstruction_worker as a valid role" do
      user = %User{roles: [:reconstruction_worker]}

      assert User.has_role?(user, :reconstruction_worker)
      assert :reconstruction_worker in Tracker.Accounts.User.Role.values()
    end
  end

  describe "register_with_github" do
    test "defaults roles to [:user]" do
      user = register_via_github!()

      assert user.roles == [:user]
    end

    test "re-registering the same github user preserves existing roles" do
      user_info = %{"id" => 1001, "login" => "octocat"}
      register_via_github!(user_info)

      Tracker.Repo.update_all("users", set: [roles: ["user", "admin"]])

      reregistered = register_via_github!(user_info)

      assert Enum.sort(reregistered.roles) == [:admin, :user]
    end
  end

  describe "roles invariants" do
    test "duplicates collapse to a unique list" do
      user =
        User
        |> Ash.Changeset.for_create(:register_with_github,
          user_info: %{"id" => 42, "login" => "octocat"},
          oauth_tokens: %{"access_token" => "tok"}
        )
        |> Ash.Changeset.force_change_attribute(:roles, [:admin, :user, :admin])
        |> Ash.create!(authorize?: false)

      assert Enum.sort(user.roles) == [:admin, :user]
    end

    test "empty roles list is rejected" do
      assert_raise Ash.Error.Invalid, fn ->
        User
        |> Ash.Changeset.for_create(:register_with_github,
          user_info: %{"id" => 43, "login" => "hubot"},
          oauth_tokens: %{"access_token" => "tok"}
        )
        |> Ash.Changeset.force_change_attribute(:roles, [])
        |> Ash.create!(authorize?: false)
      end
    end
  end

  describe "create_service_account" do
    test "admin can create a service account with given roles" do
      admin = register_via_github!() |> with_roles!([:user, :admin])

      service = User.create_service_account!("ingest", [:user, :maintainer], actor: admin)

      assert service.github_username == "service:ingest"
      assert service.github_id == nil
      assert Enum.sort(service.roles) == [:maintainer, :user]
    end

    test "non-admin actor is forbidden" do
      non_admin = register_via_github!()

      assert_raise Ash.Error.Forbidden, fn ->
        User.create_service_account!("ingest", [:user], actor: non_admin)
      end
    end

    test "duplicate service-account names are rejected" do
      admin = register_via_github!() |> with_roles!([:admin])

      User.create_service_account!("dupe", [:user], actor: admin)

      assert_raise Ash.Error.Invalid, fn ->
        User.create_service_account!("dupe", [:user], actor: admin)
      end
    end
  end

  describe "set_auto_subscribe" do
    test "both preferences default to off" do
      user = register_via_github!()

      refute user.auto_subscribe_authored_changes
      refute user.auto_subscribe_merged_changes
    end

    test "the two preferences are set independently" do
      user = register_via_github!()

      {:ok, authored_only} =
        User.set_auto_subscribe(user, %{auto_subscribe_authored_changes: true}, actor: user)

      assert authored_only.auto_subscribe_authored_changes
      refute authored_only.auto_subscribe_merged_changes

      {:ok, both} =
        User.set_auto_subscribe(
          authored_only,
          %{auto_subscribe_merged_changes: true},
          actor: user
        )

      assert both.auto_subscribe_authored_changes
      assert both.auto_subscribe_merged_changes
    end

    test "another user cannot change your preferences" do
      user = register_via_github!()
      other = register_via_github!()

      assert {:error, %Ash.Error.Forbidden{}} =
               User.set_auto_subscribe(
                 user,
                 %{auto_subscribe_authored_changes: true},
                 actor: other
               )
    end
  end

  describe "auto subscriber lookups" do
    test "authored_auto_subscriber finds only an opted-in user with that github id" do
      user = register_via_github!(%{"id" => 9001, "login" => "opted-in"})

      refute User.authored_auto_subscriber!(9001, authorize?: false)

      User.set_auto_subscribe!(user, %{auto_subscribe_authored_changes: true}, actor: user)

      assert %User{id: id} = User.authored_auto_subscriber!(9001, authorize?: false)
      assert id == user.id
    end

    test "merged_auto_subscriber is not satisfied by the authored preference" do
      user = register_via_github!(%{"id" => 9002, "login" => "author-only"})
      User.set_auto_subscribe!(user, %{auto_subscribe_authored_changes: true}, actor: user)

      refute User.merged_auto_subscriber!(9002, authorize?: false)

      User.set_auto_subscribe!(user, %{auto_subscribe_merged_changes: true}, actor: user)

      assert %User{} = User.merged_auto_subscriber!(9002, authorize?: false)
    end

    test "returns nil for an unknown github id" do
      refute User.authored_auto_subscriber!(404_404, authorize?: false)
      refute User.merged_auto_subscriber!(404_404, authorize?: false)
    end
  end

  describe "get_by_github_username" do
    test "returns the user with the given github username" do
      user = register_via_github!(%{"login" => "octocat"})

      found = User.get_by_github_username!("octocat", authorize?: false)

      assert found.id == user.id
    end

    test "raises when no user matches" do
      assert_raise Ash.Error.Invalid, fn ->
        User.get_by_github_username!("nobody", authorize?: false)
      end
    end
  end

  describe "set_mcp_access" do
    test "an admin can grant and remove MCP without changing other roles" do
      admin = register_via_github!() |> with_roles!([:admin])
      user = register_via_github!()

      refute User.has_role?(admin, :mcp)
      enabled = User.set_mcp_access!(user, true, actor: admin)
      assert Enum.sort(enabled.roles) == [:mcp, :user]
      assert User.set_mcp_access!(enabled, false, actor: admin).roles == [:user]
    end

    test "users cannot grant themselves access" do
      user = register_via_github!()

      assert_raise Ash.Error.Forbidden, fn ->
        User.set_mcp_access!(user, true, actor: user)
      end
    end
  end

  describe "grant_admin" do
    test "admin can elevate another user to admin, preserving existing roles" do
      admin = register_via_github!() |> with_roles!([:admin])
      user = register_via_github!()

      elevated = User.grant_admin!(user, actor: admin)

      assert Enum.sort(elevated.roles) == [:admin, :user]
    end

    test "is idempotent when the user is already an admin" do
      admin = register_via_github!() |> with_roles!([:admin])
      user = register_via_github!() |> with_roles!([:user, :admin])

      elevated = User.grant_admin!(user, actor: admin)

      assert Enum.sort(elevated.roles) == [:admin, :user]
    end

    test "non-admin actor is forbidden" do
      non_admin = register_via_github!()
      user = register_via_github!()

      assert_raise Ash.Error.Forbidden, fn ->
        User.grant_admin!(user, actor: non_admin)
      end
    end
  end

  describe "live_ui preference" do
    test "defaults to true on registration" do
      user = register_via_github!()

      assert user.live_ui == true
    end

    test "set_live_ui flips the preference" do
      user = register_via_github!()

      updated = User.set_live_ui!(user, %{live_ui: false}, actor: user)

      assert updated.live_ui == false
    end

    test "set_live_ui forbids another user from changing your preference" do
      user = register_via_github!()
      other = register_via_github!()

      assert_raise Ash.Error.Forbidden, fn ->
        User.set_live_ui!(user, %{live_ui: false}, actor: other)
      end
    end
  end

  describe "time zone preference" do
    test "defaults to the browser time zone on registration" do
      user = register_via_github!()

      assert is_nil(user.time_zone)
    end

    test "set_time_zone changes the user's preference" do
      user = register_via_github!()

      updated = User.set_time_zone!(user, %{time_zone: "America/New_York"}, actor: user)

      assert updated.time_zone == "America/New_York"
    end

    test "set_time_zone clears the user's override" do
      user =
        register_via_github!()
        |> then(&User.set_time_zone!(&1, %{time_zone: "America/New_York"}, actor: &1))

      updated = User.set_time_zone!(user, %{time_zone: nil}, actor: user)

      assert is_nil(updated.time_zone)
    end

    test "set_time_zone rejects an unknown zone" do
      user = register_via_github!()

      assert {:error, %Ash.Error.Invalid{}} =
               User.set_time_zone(user, %{time_zone: "Not/A_Zone"}, actor: user)
    end

    test "set_time_zone forbids another user from changing your preference" do
      user = register_via_github!()
      other = register_via_github!()

      assert {:error, %Ash.Error.Forbidden{}} =
               User.set_time_zone(user, %{time_zone: "America/New_York"}, actor: other)
    end
  end

  defp register_via_github!(overrides \\ %{}) do
    user_info =
      Map.merge(
        %{
          "id" => System.unique_integer([:positive]),
          "login" => "user_#{System.unique_integer([:positive])}"
        },
        overrides
      )

    User
    |> Ash.Changeset.for_create(:register_with_github,
      user_info: user_info,
      oauth_tokens: %{"access_token" => "tok"}
    )
    |> Ash.create!(authorize?: false)
  end

  defp with_roles!(%User{} = user, roles) do
    role_strings = Enum.map(roles, &Atom.to_string/1)

    Tracker.Repo.update_all(
      from(u in "users", where: u.github_id == ^user.github_id),
      set: [roles: role_strings]
    )

    Ash.get!(User, user.id, authorize?: false)
  end
end
