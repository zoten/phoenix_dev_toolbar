defmodule PhoenixDevToolbar.InteractionTest do
  @moduledoc false
  # `Report.interaction/2` on a real LiveView through the endpoint (ADR 13).
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.Report
  alias PhoenixDevToolbar.Report.Interaction

  setup context do
    :ok = sqlite_plugins(context)
    Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:probe")
  end

  defp open(path \\ "/demo/interaction"), do: visit(path)

  # Every message the click left in the LiveView is handled after this.
  defp settle(host) do
    _ = render_async(host)
    render(host)
  end

  defp release(host, task) do
    ref = Process.monitor(task)
    send(task, :release)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}
    settle(host)
  end

  defp counts(result),
    do: Map.new([:total, :callback, :tasks, :follow_up, :inferred], &{&1, result[&1].count})

  # The same page read a minute from now, without waiting for it.
  defp later(sid) do
    sessions = [Report.latest(kind: :request), Report.latest(kind: :live_view)]
    assert [^sid, _live] = Enum.map(sessions, & &1.sid)

    events =
      sessions |> Enum.flat_map(&PhoenixDevToolbar.Store.events(&1.sid)) |> Enum.sort_by(& &1.seq)

    Interaction.build(events, sessions,
      quiet_ms: 500,
      now: System.system_time(:microsecond) + 60_000_000,
      alive?: &Process.alive?/1,
      patterns: []
    )
  end

  test "one click: the callback, its task, its handle_info and its handle_async" do
    {host, sid} = open()
    render_hook(host, "reference", %{})
    settle(host)

    result = Report.interaction(sid)

    assert counts(result) == %{total: 5, callback: 2, tasks: 1, follow_up: 0, inferred: 2}
    assert result.tasks.started == 1
    assert %{event: "reference", view: DemoWeb.InteractionLive, component: nil} = result
    assert result.groups_total == 5

    assert Enum.sort(for group <- result.groups, group.bucket == :inferred, do: group.sql) ==
             ["SELECT 1 /* handle_async */", "SELECT 1 /* handle_info */"]

    refute result.overlapped
    # Read right away: quiet_ms has not passed.
    assert %{settled: false, usable: false, reason: "Not settled yet" <> _} = result
    assert %{settled: true, usable: true, reason: nil, total: %{count: 5}} = later(sid)
  end

  test "not settled while its task runs" do
    {host, sid} = open()
    render_hook(host, "held", %{})
    assert_receive {:task, task}

    assert %{settled: false, usable: false, reason: "A task this event started" <> _} =
             Report.interaction(sid)

    release(host, task)
  end

  test "a task started by mount is not the click's" do
    {host, sid} = open("/demo/interaction?mount_task=1")
    assert_receive {:task, task}
    render_hook(host, "one", %{})
    release(host, task)

    assert %{total: %{count: 1}, tasks: %{count: 0, started: 0}, overlapped: false} =
             Report.interaction(sid)
  end

  test "a second click overlaps the first, whose late task query stays its own" do
    {host, sid} = open()
    render_hook(host, "held", %{})
    assert_receive {:task, task}
    render_hook(host, "one", %{})
    release(host, task)

    first = Report.interaction(sid, event: "held")
    second = Report.interaction(sid, event: "one")

    assert counts(first) == %{total: 1, callback: 0, tasks: 1, follow_up: 0, inferred: 0}
    assert %{overlapped: true, usable: false, reason: "Another event ran" <> _} = first
    assert counts(second) == %{total: 1, callback: 1, tasks: 0, follow_up: 0, inferred: 0}
    assert %{overlapped: true, usable: false, reason: "A task of an earlier event" <> _} = second
  end

  test "assign_async" do
    {host, sid} = open()
    render_hook(host, "assign", %{})
    settle(host)

    assert %{total: %{count: 1}, tasks: %{count: 1, started: 1}} = Report.interaction(sid)
  end

  test "a LiveComponent event and its task" do
    {host, sid} = open()
    host |> element("#component-load") |> render_click()
    settle(host)

    result = Report.interaction(sid)

    assert counts(result) == %{total: 2, callback: 1, tasks: 1, follow_up: 0, inferred: 0}
    assert %{component: DemoWeb.InteractionComponent, event: "load"} = result
  end

  test "a task awaited inside the callback counts for the callback" do
    {host, sid} = open()
    render_hook(host, "await", %{})

    assert %{callback: %{count: 1}, tasks: %{count: 0, started: 0}} = Report.interaction(sid)
  end

  test "nil without such a page or event, an error for a bad quiet_ms" do
    {host, sid} = open()

    assert Report.interaction(sid) == nil
    render_hook(host, "one", %{})
    assert Report.interaction(sid, event: "nope") == nil
    assert Report.interaction("missing") == nil
    assert_raise ArgumentError, fn -> Report.interaction(sid, quiet_ms: 0) end
  end
end
