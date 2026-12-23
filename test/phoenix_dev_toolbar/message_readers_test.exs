defmodule PhoenixDevToolbar.MessageReadersTest do
  @moduledoc false
  # What `Report`, MCP and the LiveView tab make of traced messages (ADR 07, 13,
  # 19), on real LiveViews through the endpoint. One tracer on the node: not
  # async.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.McpHelpers, only: [mcp_call: 2]
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.MessageTracer
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Store

  @probe "interaction:probe"

  setup context do
    :ok = Phoenix.PubSub.subscribe(DemoWeb.PubSub, @probe)

    :ok =
      with_plugins([
        {Plugins.Ecto, repos: [DemoWeb.SQLiteRepo]},
        {Plugins.LiveView, trace_messages: Map.get(context, :trace, true)}
      ])
  end

  defp open(path \\ "/demo/interaction") do
    {host, sid} = visit(path)
    _ = :sys.get_state(MessageTracer)
    {host, sid}
  end

  # Every message and task so far is handled, and its events stored.
  defp settle(host) do
    _ = render_async(host)
    _ = render(host)
    delivered(host.pid)
  end

  defp release(host, task) do
    ref = Process.monitor(task)
    send(task, :release)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}
    settle(host)
  end

  defp entries(sid, callback),
    do: Report.callbacks(sid, callback: callback)

  # The labels of the queries of each message, in the messages' order.
  defp queried(sid) do
    by_message =
      sid
      |> Report.queries()
      |> Enum.filter(& &1.message)
      |> Enum.group_by(& &1.callback, &label/1)

    by_message
  end

  defp label(%{sql: sql}) do
    [_, label] = Regex.run(~r{/\* (.*) \*/}, sql)
    label
  end

  defp counts(result),
    do: Map.new([:total, :callback, :tasks, :follow_up, :inferred], &{&1, result[&1].count})

  describe "with tracing on" do
    @describetag :trace_sessions

    test "three messages are three entries, each with its own queries" do
      {host, sid} = open()

      for name <- ["first", "second", "third"], do: send(host.pid, {:query, name})
      settle(host)

      assert [one, two, three] = entries(sid, "handle_info")

      for entry <- [one, two, three] do
        assert %{
                 inferred: false,
                 message: "{:query, ...}",
                 queries: 1,
                 component: nil,
                 view: DemoWeb.InteractionLive,
                 event: nil,
                 error: nil
               } = entry

        assert entry.duration_us >= entry.query_us
      end

      assert queried(sid) == %{handle_info: ["first", "second", "third"]}
      assert Enum.all?(Report.callbacks(sid), &(&1.inferred == false))

      summary = Report.summary(sid)
      assert summary.unattributed.count == 0
      assert summary.callbacks.messages == 3
      assert summary.callbacks.count == length(Report.callbacks(sid))
      assert %{callback: :handle_info, message: "{:query, ...}"} = summary.callbacks.heaviest

      assert [%{key: "DemoWeb.InteractionLive handle_info {:query, ...}", count: 3}] =
               Report.query_groups(sid, :callback)

      assert Report.markdown(sid) =~ "DemoWeb.InteractionLive handle_info {:query, ...}"
    end

    test "a message without a query is there, and real callbacks have no message" do
      {host, sid} = open()
      send(host.pid, :quiet)
      settle(host)

      assert [%{queries: 0, query_us: 0, message: ":quiet"}] = entries(sid, "handle_info")
      assert [%{message: nil} | _] = entries(sid, "mount")
      assert Report.callbacks(sid, event: "one") == []
    end

    test "an N+1 group names the messages it repeated in" do
      {host, sid} = open()
      for _ <- 1..5, do: send(host.pid, {:query, "same"})
      settle(host)

      assert [%{ran_in: ran_in}] = Report.n_plus_one(sid)
      assert length(ran_in) == 5
      assert Enum.all?(ran_in, &match?(%{message: "{:query, ...}", count: 1}, &1))

      assert Enum.sort(Enum.map(ran_in, & &1.seq)) ==
               Enum.map(entries(sid, "handle_info"), & &1.seq)
    end

    test "the reference click" do
      {host, sid} = open()
      render_hook(host, "reference", %{})
      settle(host)

      result = Report.interaction(sid)

      assert counts(result) == %{total: 5, callback: 2, tasks: 2, follow_up: 0, inferred: 1}
      assert result.tasks.started == 1

      assert result.groups |> Enum.map(&{&1.bucket, &1.message}) |> Enum.sort() == [
               {:callback, nil},
               {:callback, nil},
               {:inferred, ":reload"},
               {:tasks, nil},
               {:tasks, ":load"}
             ]

      assert [%{message: ":reload", queries: 1}] = entries(sid, "handle_info")
      assert [%{message: ":load", queries: 1, inferred: false}] = entries(sid, "handle_async")

      # Quiet for longer than quiet_ms.
      refute_receive :never, 250

      assert %{usable: true, reason: nil, total: %{count: 5}} =
               Report.interaction(sid, quiet_ms: 200)
    end

    test "a task whose handle_async was not recorded makes the click unusable" do
      {host, sid} = open()
      render_hook(host, "silent", %{})
      assert_receive {:task, task}
      # The process's share of this second is used up.
      for _ <- 1..60, do: send(host.pid, :quiet)
      release(host, task)

      assert entries(sid, "handle_async") |> Enum.reject(& &1.inferred) == []

      assert %{usable: false, reason: "Message tracing has no record" <> _} =
               Report.interaction(sid)
    end

    test "a cancelled task still has its handle_async recorded" do
      {host, sid} = open()
      render_hook(host, "silent", %{})
      assert_receive {:task, _task}
      render_hook(host, "cancel", %{})
      settle(host)

      assert [%{message: ":load"}] = entries(sid, "handle_async")
      assert %{tasks: %{count: 1}} = Report.interaction(sid, event: "silent")
    end

    test "messages past their cap are counted in the summary, and compare says so" do
      limits = Store.limits()
      on_exit(fn -> Store.put_limits(limits) end)
      {_host, before} = open()
      {host, sid} = open()
      Store.put_limits(max_events: 5)
      for _ <- 1..20, do: send(host.pid, :quiet)
      settle(host)
      _ = :sys.get_state(Store)

      assert %{callbacks: %{messages_trimmed: trimmed}} = Report.summary(sid)
      assert trimmed > 0
      assert Report.compare(before, sid).warning =~ "traced messages were trimmed"
    end

    test "a LiveView crash in a message is an entry and makes the click unusable" do
      Process.flag(:trap_exit, true)
      {host, sid} = open()

      ExUnit.CaptureLog.capture_log(fn ->
        ref = Process.monitor(host.pid)
        render_hook(host, "crash_later", %{})
        pid = host.pid
        assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
        PhoenixDevToolbar.ProcessHelpers.wait_until(fn -> entries(sid, "handle_info") != [] end)
      end)

      assert [%{message: ":crash", error: "crashed"}] = entries(sid, "handle_info")
      assert %{usable: false, reason: "The LiveView has exited" <> _} = Report.interaction(sid)
    end

    test "a task that queries while a message runs is not the message's" do
      {host, sid} = open()
      render_hook(host, "held", %{})
      assert_receive {:task, task}

      send(host.pid, {:release, task})
      settle(host)

      assert [%{queries: 1}] = entries(sid, "handle_info")
      assert queried(sid) == %{handle_info: ["releasing"]}
      assert [%{callback: :async, inferred: true, queries: 1}] = entries(sid, "async")
    end

    test "a task the message awaited is its own" do
      {host, sid} = open()
      send(host.pid, :await)
      settle(host)

      assert [%{queries: 1}] = entries(sid, "handle_info")
      assert queried(sid) == %{handle_info: ["awaited"]}
    end

    test "a detached task of an earlier event is not a later message's" do
      {host, sid} = open()
      render_hook(host, "detached", %{})
      assert_receive {:task, task}

      send(host.pid, {:release, task})
      settle(host)

      assert queried(sid) == %{handle_info: ["releasing"]}
    end

    test "two LiveViews on one page keep their own messages" do
      {host, sid} = open("/demo/interaction?nested=1")
      child = find_live_child(host, "nested-child")
      _ = :sys.get_state(MessageTracer)

      send(child.pid, {:query, "child"})
      send(host.pid, {:query, "parent"})
      _ = render(child)
      delivered(child.pid)
      settle(host)

      assert [_, _] = messages = entries(sid, "handle_info")
      assert Enum.map(messages, & &1.queries) == [1, 1]

      assert messages |> Enum.map(& &1.view) |> Enum.sort() ==
               [DemoWeb.InteractionChildLive, DemoWeb.InteractionLive]

      assert sid |> Report.query_groups(:callback) |> Enum.map(& &1.key) |> Enum.sort() == [
               "DemoWeb.InteractionChildLive handle_info {:query, ...}",
               "DemoWeb.InteractionLive handle_info {:query, ...}"
             ]

      assert Enum.sort(queried(sid).handle_info) == ["child", "parent"]
    end

    test "a task of an earlier event does not count for the next" do
      {host, sid} = open()
      render_hook(host, "silent", %{})
      assert_receive {:task, task}
      render_hook(host, "one", %{})
      release(host, task)

      first = Report.interaction(sid, event: "silent")
      second = Report.interaction(sid, event: "one")

      assert %{callback: %{count: 1}, tasks: %{count: 1}} = first
      assert counts(second) == %{total: 1, callback: 1, tasks: 0, follow_up: 0, inferred: 0}
      assert %{usable: false, reason: "A task was already running" <> _} = second
    end

    test "MCP carries the message" do
      {host, sid} = open()
      send(host.pid, {:query, "mcp"})
      settle(host)

      assert %{"queries" => [%{"message" => "{:query, ...}", "callback" => "handle_info"}]} =
               mcp_call("page_queries", %{"sid" => sid})

      assert %{"callbacks" => callbacks} = mcp_call("page_callbacks", %{"sid" => sid})
      assert Enum.any?(callbacks, &(&1["message"] == "{:query, ...}"))
    end

    test "the tab lists the messages among the callbacks, with a profiler line each" do
      {host, sid} = open()
      render_hook(host, "one", %{})
      send(host.pid, {:query, "panel"})
      send(host.pid, :quiet)
      settle(host)

      panel = open_panel(sid)
      panel |> element("#pdt-tab-live_view") |> render_click()
      [queried, quiet] = entries(sid, "handle_info")
      row = "#pdt-lv-log #pdt-lv-#{queried.seq}[data-pdt-row='message']"

      assert has_element?(panel, row <> "[data-pdt-message='{:query, ...}']")
      assert has_element?(panel, row <> "[data-pdt-callback='handle_info']")
      assert has_element?(panel, row <> "[data-pdt-queries='1'][data-pdt-duration-us]")
      refute has_element?(panel, row <> "[data-pdt-error]")
      refute has_element?(panel, row <> "[data-pdt-skipped]")
      assert has_element?(panel, "#pdt-lv-#{quiet.seq}[data-pdt-queries='0']")

      assert has_element?(
               panel,
               "#pdt-profiler-table tr[data-pdt-callback='handle_info {:query, ...}']"
             )

      # A message that arrives while the tab is open.
      send(host.pid, {:query, "live"})
      settle(host)
      flush(panel)
      newest = sid |> entries("handle_info") |> List.last()
      assert has_element?(panel, "#pdt-lv-#{newest.seq}[data-pdt-queries='1']")
    end

    test "skipped and crashed messages are marked on their row" do
      {host, sid} = open()

      :ok =
        Store.insert(
          sid,
          PhoenixDevToolbar.Event.new(:live_view_message, :message, %{
            callback: :handle_info,
            message: ":tick",
            pid: host.pid,
            component: nil,
            crashed?: true,
            skipped: 3
          })
        )

      panel = open_panel(sid)
      panel |> element("#pdt-tab-live_view") |> render_click()

      assert has_element?(
               panel,
               "[data-pdt-row='message'][data-pdt-error][data-pdt-skipped='3']"
             )
    end
  end

  describe "with tracing off" do
    @describetag trace: false

    test "the reads are those of an untraced app" do
      {host, sid} = open()
      render_hook(host, "reference", %{})
      settle(host)

      assert counts(Report.interaction(sid)) ==
               %{total: 5, callback: 2, tasks: 1, follow_up: 0, inferred: 2}

      assert [%{inferred: true, message: nil, duration_us: nil}] = entries(sid, "handle_info")
      assert Enum.all?(Report.callbacks(sid), &(&1.message == nil))
      assert Enum.all?(Report.queries(sid), &(&1.message == nil))
      assert Report.summary(sid).callbacks.messages == 0
    end
  end
end
