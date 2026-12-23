defmodule PhoenixDevToolbar.InteractionUsableTest do
  @moduledoc false
  # The ordinary LiveView patterns in which a count can still change, or holds
  # queries that are not the click's: `Report.interaction/2` says so (ADR 13).
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.Report

  # A silence longer than this closes the window in the late reads.
  @quiet_ms 100

  setup context do
    :ok = sqlite_plugins(context)
    Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:probe")
    {host, sid} = visit("/demo/interaction")
    %{host: host, sid: sid}
  end

  # Lets `quiet_ms` pass: nothing sends `:never`.
  defp pause, do: refute_receive(:never, @quiet_ms + 50)

  defp read(sid, opts \\ []), do: Report.interaction(sid, [quiet_ms: @quiet_ms] ++ opts)

  # A silence, then the held process goes on and the page settles.
  defp release_late(host, held) do
    pause()
    send(held, :release)
    _ = render_async(host)
    render(host)
  end

  defp click(host, event) do
    render_hook(host, event, %{})
    assert_receive {:task, held}
    held
  end

  test "a normal click is usable", %{host: host, sid: sid} do
    render_hook(host, "reference", %{})
    _ = render_async(host)
    _ = render(host)
    pause()

    assert %{total: %{count: 5}, settled: true, usable: true, reason: nil} =
             Report.interaction(sid, quiet_ms: @quiet_ms)
  end

  for {name, event, early} <- [
        {"push_patch, then a task in handle_params", "patch", "The LiveView is busy"},
        {"a message to itself whose handle_info starts a task", "self_message",
         "The LiveView is busy"},
        {"a task whose handle_async starts another", "chain", "The LiveView is busy"},
        {"a task silent longer than quiet_ms", "silent", "A task this event started"}
      ] do
    test name, %{host: host, sid: sid} do
      held = click(host, unquote(event))

      early = read(sid)
      assert %{settled: false, usable: false} = early
      assert early.reason =~ unquote(early)

      release_late(host, held)

      assert %{usable: false, reason: "Something ran after a silence" <> _} = read(sid)
    end
  end

  test "a busy handle_info: answered within the budget, then unusable", context do
    %{host: host, sid: sid} = context
    held = click(host, "busy_info")

    {microseconds, early} = :timer.tc(fn -> read(sid) end)

    assert %{settled: false, usable: false, reason: "The LiveView is busy" <> _} = early
    assert microseconds < 5_000_000

    release_late(host, held)

    assert %{usable: false, reason: "Something ran after a silence" <> _} = read(sid)
  end

  test "a mount task finishing after an unrelated click" do
    {host, sid} = visit("/demo/interaction?mount_task=1")
    assert_receive {:task, held}
    render_hook(host, "one", %{})

    assert %{total: %{count: 1}, usable: false, reason: "A task was already" <> _} = read(sid)

    release_late(host, held)

    assert %{total: %{count: 1}, usable: false, reason: "A task was already" <> _} = read(sid)
  end

  test "more than 20 tasks", %{host: host, sid: sid} do
    render_hook(host, "many", %{})

    held =
      for _n <- 1..25 do
        assert_receive {:task, task}
        task
      end

    assert %{usable: false, reason: "More than 20 async tasks" <> _} = read(sid)

    Enum.each(held, &send(&1, :release))
    _ = render_async(host)
    pause()

    assert %{usable: false, reason: "More than 20 async tasks" <> _} = read(sid)
  end

  test "a detached task of click A querying during click B", %{host: host, sid: sid} do
    detached = click(host, "detached")
    pid = detached |> :erlang.pid_to_list() |> List.to_string()
    render_hook(host, "release_inside", %{"pid" => pid})

    at_once = read(sid)
    pause()
    late = read(sid)

    for result <- [at_once, late] do
      assert %{total: %{count: 1}, callback: %{count: 1}, usable: false} = result
      assert result.reason =~ "A task was already running"
    end
  end

  test "a handle_info that crashes after the event hides nothing", %{host: host, sid: sid} do
    Process.flag(:trap_exit, true)
    ref = Process.monitor(host.pid)

    ExUnit.CaptureLog.capture_log(fn ->
      render_hook(host, "crash_later", %{})
      assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    end)

    pause()
    assert %{callback: %{count: 1}, usable: false, reason: reason} = read(sid)
    assert reason =~ "has exited"
  end

  test "a page whose LiveView has exited", %{host: host, sid: sid} do
    render_hook(host, "one", %{})
    Process.flag(:trap_exit, true)
    ref = Process.monitor(host.pid)
    GenServer.stop(host.pid)
    assert_receive {:DOWN, ^ref, :process, _pid, _reason}
    pause()

    assert %{total: %{count: 1}, usable: false, reason: "The LiveView has exited" <> _} =
             read(sid)
  end

  test "SQL that is not UTF-8 stays readable", %{host: host, sid: sid} do
    render_hook(host, "bad_sql", %{})

    assert [%{sql: sql}] = read(sid).groups
    assert String.valid?(sql)
    assert sql =~ "bytes"
  end
end
