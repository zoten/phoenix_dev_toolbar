defmodule PhoenixDevToolbar.InteractionCollectTest do
  @moduledoc false
  # What the collectors store to tell an interaction's queries apart (ADR 02).
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Store

  setup context do
    :ok = sqlite_plugins(context)
    :ok = Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:probe")
    {host, sid} = visit("/demo/interaction")
    %{host: host, sid: sid, live_sid: live_sid(sid)}
  end

  test "a handle_event stores the tasks it started, a query its pids", context do
    %{host: host, live_sid: sid} = context
    render_hook(host, "reference", %{})
    _ = render_async(host)

    assert [%{async_running: [], async_pids: [task]}] = event_data(sid, "reference")

    assert [lv | _] = pids(sid, "callback_1")
    assert lv == host.pid
    assert [^task, lv | _] = pids(sid, "task")
    assert lv == host.pid
    assert length(pids(sid, "task")) <= 5
  end

  test "a task already running is not one the event started", context do
    %{host: host, live_sid: sid} = context
    render_hook(host, "held", %{})
    assert_receive {:task, task}
    render_hook(host, "one", %{})

    assert [%{async_running: [^task], async_pids: []}] = event_data(sid, "one")
    assert [%{async_running: [], async_pids: [^task]}] = event_data(sid, "held")

    release(host, task)
  end

  test "the other callbacks store what is in flight" do
    {_host, sid} = visit("/demo/interaction?mount_task=1")
    assert_receive {:task, task}
    live = Enum.find(PhoenixDevToolbar.Report.sessions(kind: :live_view), &(&1.parent == sid))
    mount = Enum.find(Store.events(live.sid), &(&1.data[:callback] == :mount))

    assert mount.data.async_inflight == [task]
    send(task, :release)
  end

  test "a component event stores its own component's tasks", context do
    %{host: host, live_sid: sid} = context
    host |> element("#component-load") |> render_click()
    _ = render_async(host)

    assert [%{async_pids: [_task], component: DemoWeb.InteractionComponent}] =
             event_data(sid, "load")
  end

  test "the start of a handle_event records nothing, other callbacks store no pids", context do
    %{host: host, live_sid: sid} = context
    render_hook(host, "one", %{})
    callbacks = for %Event{kind: :callback, data: data} <- Store.events(sid), do: data

    assert Enum.count(callbacks, &(&1.callback == :handle_event)) == 1

    for data <- callbacks, data.callback != :handle_event do
      refute Map.has_key?(data, :async_pids)
      assert data.async_inflight == []
    end
  end

  test "a stop without a snapshot credits nothing, an exception drops the snapshot" do
    socket = %Phoenix.LiveView.Socket{
      view: DemoWeb.InteractionLive,
      private: %{live_temp: %{}, live_async: %{load: {make_ref(), self(), :start}}}
    }

    metadata = %{socket: socket, event: "go", params: %{}}

    [start, stop, exception] =
      for stage <- [:start, :stop, :exception],
          do: [:phoenix, :live_view, :handle_event, stage]

    assert {:record, %Event{data: %{async_running: [], async_pids: []}}} =
             collect(stop, metadata)

    assert collect(start, metadata) == :skip
    crash = Map.merge(metadata, %{kind: :error, reason: :boom, stacktrace: []})
    assert {:record, %Event{}} = collect(exception, crash)

    assert {:record, %Event{data: %{async_pids: []}}} = collect(stop, metadata)
  end

  defp collect(event, metadata) do
    PhoenixDevToolbar.Plugins.LiveView.collect(
      event,
      {%{duration: 1}, metadata},
      %PhoenixDevToolbar.Context{sid: "s", source: :self, span: 1}
    )
  end

  defp release(host, task) do
    ref = Process.monitor(task)
    send(task, :release)
    assert_receive {:DOWN, ^ref, :process, ^task, _reason}
    render(host)
  end

  defp live_sid(sid) do
    [live] = PhoenixDevToolbar.Report.sessions(kind: :live_view)
    assert live.parent == sid
    live.sid
  end

  defp event_data(sid, name) do
    for %Event{kind: :callback, data: %{event: ^name} = data} <- Store.events(sid), do: data
  end

  defp pids(sid, label) do
    [pids] =
      for %Event{kind: :query, data: %{sql: sql, pids: pids}} <- Store.events(sid),
          sql =~ "/* #{label} */",
          do: pids

    pids
  end
end
