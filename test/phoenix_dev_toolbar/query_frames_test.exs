defmodule PhoenixDevToolbar.QueryFramesTest do
  # The caller and noise readers of a query's stored stacktrace (ADR 08).
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.QueryFrames

  @patterns QueryFrames.default_patterns()

  # A permission check several frames below the LiveView that ran it.
  @policy_stack [
    "lib/demo/events/governance.ex:270: Demo.Events.Governance.admin_for_event?/2",
    "lib/demo/events/event_team.ex:149: Demo.Events.EventTeam.can?/3",
    "lib/demo/policy/helpers.ex:25: Demo.Policy.Helpers.check/2",
    "lib/demo/policy.ex:555: Demo.Policy.dispatch/3",
    "lib/demo_web/live/weigh_in_live.ex:63: DemoWeb.WeighInLive.mount/3",
    "lib/phoenix/live_view/utils.ex:350: Phoenix.LiveView.Utils.maybe_call_mount!/3"
  ]

  describe "caller/2" do
    test "the first frame of a Web module, past the Repo call site" do
      assert QueryFrames.caller(@policy_stack, @patterns) ==
               "lib/demo_web/live/weigh_in_live.ex:63: DemoWeb.WeighInLive.mount/3"
    end

    test "a LiveView callback or an on_mount hook outside a Web namespace" do
      on_mount = [
        "lib/demo/accounts.ex:9: Demo.Accounts.get_user!/1",
        "lib/demo/auth.ex:30: Demo.Auth.on_mount/4"
      ]

      assert QueryFrames.caller(on_mount, @patterns) ==
               "lib/demo/auth.ex:30: Demo.Auth.on_mount/4"

      anonymous = [
        "lib/demo/a.ex:1: Demo.A.f/0",
        "lib/demo/b.ex:2: anonymous fn/1 in Demo.Page.handle_event/3"
      ]

      assert QueryFrames.caller(anonymous, @patterns) ==
               "lib/demo/b.ex:2: anonymous fn/1 in Demo.Page.handle_event/3"
    end

    test "never a framework frame, nor a context function that shares a callback name" do
      stack = [
        "lib/demo/posts.ex:4: Demo.Posts.update/2",
        "lib/demo/posts.ex:9: Demo.Posts.render/1",
        "lib/phoenix/live_view/channel.ex:1: Phoenix.LiveView.Channel.mount/3"
      ]

      # Falls back to the frame after the origin.
      assert QueryFrames.caller(stack, @patterns) == "lib/demo/posts.ex:9: Demo.Posts.render/1"
    end

    test "the origin itself when it is web code; nil without a stacktrace" do
      assert QueryFrames.caller(["lib/x.ex:1: DemoWeb.PageLive.load/1"], @patterns) ==
               "lib/x.ex:1: DemoWeb.PageLive.load/1"

      assert QueryFrames.caller(["lib/x.ex:1: Demo.X.f/0"], @patterns) == nil
      assert QueryFrames.caller([], @patterns) == nil
    end

    test "caller_modules: regexes or module name prefixes replace the defaults" do
      assert QueryFrames.caller(@policy_stack, ["Demo.Policy."]) ==
               "lib/demo/policy/helpers.ex:25: Demo.Policy.Helpers.check/2"

      assert QueryFrames.caller(@policy_stack, [~r/EventTeam\z/]) ==
               "lib/demo/events/event_team.ex:149: Demo.Events.EventTeam.can?/3"
    end
  end

  describe "noise/1" do
    test "CheckRepoStatus queries, by frame or by schema_migrations SQL" do
      assert QueryFrames.noise(%{
               sql: ~s(CREATE TABLE IF NOT EXISTS "schema_migrations" ...),
               stacktrace: []
             }) == "check_repo_status"

      assert QueryFrames.noise(%{
               sql: ~s(SELECT s0."version" FROM "other" AS s0),
               stacktrace: [
                 "lib/phoenix_ecto/check_repo_status.ex:1: Phoenix.Ecto.CheckRepoStatus.call/2"
               ]
             }) == "check_repo_status"
    end

    test "framework when no frame is the host's; nil for host queries or no stacktrace" do
      assert QueryFrames.noise(%{
               sql: "SELECT 1",
               stacktrace: [
                 "lib/plug/x.ex:1: Plug.X.call/2",
                 "gen_server.erl:1: :gen_server.call/3"
               ]
             }) == "framework"

      assert QueryFrames.noise(%{sql: "SELECT 1", stacktrace: @policy_stack}) == nil
      assert QueryFrames.noise(%{sql: "SELECT 1", stacktrace: []}) == nil
    end

    test "a transaction statement from framework frames only is not framework noise" do
      data = %{sql: "commit", stacktrace: ["gen_server.erl:1: :gen_server.call/3"]}

      assert QueryFrames.noise(data) == nil
      assert QueryFrames.transaction(data) == :commit
    end

    test "a CheckRepoStatus transaction statement stays noise, never both" do
      data = %{
        sql: "begin",
        stacktrace: ["lib/x.ex:1: Phoenix.Ecto.CheckRepoStatus.call/2"]
      }

      assert QueryFrames.noise(data) == "check_repo_status"
      assert QueryFrames.transaction(data) == nil
    end
  end

  describe "transaction/1" do
    test "the words Ecto logs and the statements an adapter or the host may run" do
      for {kind, statements} <- [
            begin: [
              "begin",
              "BEGIN",
              " Begin ; ",
              "BEGIN TRANSACTION",
              "BEGIN IMMEDIATE",
              "BEGIN IMMEDIATE TRANSACTION",
              "BEGIN EXCLUSIVE TRANSACTION",
              "BEGIN DEFERRED",
              "BEGIN WORK",
              "START TRANSACTION",
              "BEGIN ISOLATION LEVEL SERIALIZABLE",
              "BEGIN ISOLATION LEVEL SERIALIZABLE, READ ONLY",
              "START TRANSACTION READ ONLY"
            ],
            commit: ["commit", "COMMIT;", "COMMIT TRANSACTION", "commit work\n"],
            rollback: ["rollback", "ROLLBACK", "ROLLBACK TRANSACTION;", "ROLLBACK WORK"]
          ],
          sql <- statements do
        assert {sql, QueryFrames.transaction(%{sql: sql})} == {sql, kind}
      end
    end

    test "nil for savepoints and statements merely containing the word" do
      for sql <- [
            "SAVEPOINT x",
            "ROLLBACK TO SAVEPOINT x",
            "ROLLBACK TO SAVEPOINT x;RELEASE SAVEPOINT x",
            "RELEASE SAVEPOINT x",
            "SELECT 'begin'",
            "SELECT * FROM commits",
            "BEGIN; SELECT 1",
            "COMMIT PREPARED 'x'",
            "beginning",
            ""
          ] do
        assert {sql, QueryFrames.transaction(%{sql: sql})} == {sql, nil}
      end
    end

    test "never raises on a missing or odd sql" do
      for data <- [%{}, %{sql: nil}, %{sql: :begin}, %{sql: <<255, 254>>}] do
        assert QueryFrames.transaction(data) == nil
      end
    end
  end
end
