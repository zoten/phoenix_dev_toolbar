defmodule PhoenixDevToolbar.CollectorTest do
  # Telemetry handlers and the Store are node global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import PhoenixDevToolbar.PageHelpers, only: [attach_plugins: 0]
  import PhoenixDevToolbar.ProcessHelpers

  alias PhoenixDevToolbar.Attribution
  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Notify
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.TestPlugins.BadEvents
  alias PhoenixDevToolbar.TestPlugins.Configured
  alias PhoenixDevToolbar.TestPlugins.Echo
  alias PhoenixDevToolbar.TestPlugins.Raising
  alias PhoenixDevToolbar.TestPlugins.Spy

  @event [:pdt_test, :echo]

  setup do
    Store.reset()

    on_exit(fn ->
      attach_plugins()
      Store.reset()
    end)

    %Session{sid: sid} = Store.new_session(Session.new(:request))
    %{sid: sid}
  end

  defp emit(metadata), do: :telemetry.execute(@event, %{}, metadata)

  defmodule UmbrellaProject do
    def project, do: [apps_path: "apps", version: "0.0.1", deps: []]
  end

  describe "project_root/0" do
    test "is the Mix project's directory" do
      attach_plugins()
      assert Collector.project_root() == File.cwd!()
    end

    test "is the umbrella's directory in an umbrella" do
      root = Path.join(System.tmp_dir!(), "pdt_umbrella_#{System.unique_integer([:positive])}")
      Mix.Project.push(UmbrellaProject, Path.join(root, "mix.exs"))

      try do
        attach_plugins()
        assert Collector.project_root() == Path.expand(root)
      after
        Mix.Project.pop()
      end
    end

    test "is nil without a Mix project" do
      project = Mix.Project.pop()

      try do
        attach_plugins()
        assert Collector.project_root() == nil
      after
        Mix.Project.push(project.name, project.file)
      end
    end
  end

  test "ignores events from untracked processes", %{sid: sid} do
    Collector.attach([Echo])

    in_process(fn -> emit(%{value: 1}) end)

    assert Store.events(sid) == []
  end

  test "an untracked process never reaches a plugin's collect/3", %{sid: sid} do
    Collector.attach([{Spy, pid: self()}])

    in_process(fn -> emit(%{value: 1}) end)
    refute_received {:spy_collected, _event, _source}

    tracked(sid, fn -> emit(%{value: 2}) end)
    assert_received {:spy_collected, @event, :self}
  end

  describe "the handler's own failure path" do
    # The failure log is once per error class, kept in :persistent_term.
    setup do
      key = {Collector, :logged, :error, :other}
      :persistent_term.erase(key)
      on_exit(fn -> :persistent_term.erase(key) end)
    end

    test "survives the Store being down and stays attached", %{sid: sid} do
      Collector.attach([Echo])
      Attribution.track(sid)

      stop_store!()

      assert emit(%{value: 1}) == :ok
      assert [%{id: {Collector, @event}}] = :telemetry.list_handlers(@event)
    end

    test "malformed mount metadata is logged once and the handler stays attached" do
      event = [:phoenix, :live_view, :mount, :start]
      Collector.attach([Echo])

      log =
        capture_log(fn ->
          assert :telemetry.execute(event, %{}, %{socket: :nope}) == :ok
          assert :telemetry.execute(event, %{}, %{socket: :nope}) == :ok
        end)

      assert [_] = Regex.scan(~r/collector raised/, log)
      assert Enum.any?(:telemetry.list_handlers(event), &match?(%{id: {Collector, ^event}}, &1))
    end
  end

  test "records events from tracked processes and notifies subscribers", %{sid: sid} do
    Collector.attach([Echo])
    Notify.subscribe(sid)

    tracked(sid, fn -> emit(%{value: 1}) end)

    assert [%Event{plugin: :echo, data: %{value: 1, source: :self}}] = Store.events(sid)
    assert_receive {:pdt_event, ^sid}
  end

  test "attributes Task.async children to the caller's session", %{sid: sid} do
    Collector.attach([Echo])

    tracked(sid, fn -> fn -> emit(%{value: 2}) end |> Task.async() |> Task.await() end)

    assert [%Event{data: %{value: 2, source: :caller}}] = Store.events(sid)
  end

  test "records nothing when the plugin skips", %{sid: sid} do
    Collector.attach([Echo])

    tracked(sid, fn -> emit(%{skip: true}) end)

    assert Store.events(sid) == []
  end

  test "quarantines a raising plugin, logs once and keeps the others working", %{sid: sid} do
    Collector.attach([Raising, Echo])

    log = capture_log(fn -> tracked(sid, fn -> emit(%{value: 1}) end) end)

    assert log =~ "PhoenixDevToolbar.TestPlugins.Raising"
    assert Collector.quarantined?(Raising)
    assert [%{id: {Collector, @event}}] = :telemetry.list_handlers(@event)

    assert capture_log(fn -> tracked(sid, fn -> emit(%{value: 2}) end) end) == ""
    assert sid |> Store.events() |> Enum.map(& &1.data.value) == [1, 2]
  end

  test "attach/1 releases quarantined plugins", %{sid: sid} do
    capture_log(fn ->
      Collector.attach([Raising])
      tracked(sid, fn -> emit(%{}) end)
    end)

    assert Collector.quarantined?(Raising)

    Collector.attach([Raising])

    refute Collector.quarantined?(Raising)
  end

  test "hands each plugin its init/1 config, and lists the attached plugins", %{sid: sid} do
    Collector.attach([{Configured, label: "from opts"}, Echo])

    tracked(sid, fn -> emit(%{value: 1}) end)

    assert [{Configured, %{label: "from opts"}}, {Echo, []}] = Collector.plugins()

    assert [%Event{plugin: :configured, data: %{label: "from opts"}}, %Event{plugin: :echo}] =
             Store.events(sid)
  end

  test "leaves out, with an error log, a plugin whose init/1 fails", %{sid: sid} do
    log = capture_log(fn -> Collector.attach([{Configured, label: 1}, Echo]) end)

    assert log =~ "Configured is disabled: init/1 returned an error: label must be a string"
    assert [{Echo, []}] = Collector.plugins()

    tracked(sid, fn -> emit(%{value: 1}) end)
    assert [%Event{plugin: :echo}] = Store.events(sid)
  end

  test "skips a plugin with malformed event names instead of failing the attach", %{sid: sid} do
    log =
      capture_log(fn ->
        assert Collector.attach([{BadEvents, events: [["not", "atoms"]]}, Echo]) == :ok
        assert Collector.attach([{BadEvents, events: [[]]}, Echo]) == :ok
      end)

    assert log =~ "telemetry_events/1 must return lists of atoms"
    assert [{Echo, []}] = Collector.plugins()

    tracked(sid, fn -> emit(%{value: 1}) end)
    assert [%Event{plugin: :echo}] = Store.events(sid)
  end

  test "an event name listed twice by a plugin records once", %{sid: sid} do
    Collector.attach([{BadEvents, events: [@event, @event]}])

    tracked(sid, fn -> emit(%{}) end)

    assert [%Event{plugin: :bad_events}] = Store.events(sid)
  end

  test "the handler config is nil: nothing is copied into emitting processes" do
    Collector.attach([{Configured, label: String.duplicate("x", 1000)}])

    assert [%{config: nil}] = :telemetry.list_handlers(@event)
  end

  test "garbage entries given to attach/1 directly are skipped" do
    log = capture_log(fn -> assert Collector.attach(["nope", {Echo, :x}, Echo]) == :ok end)

    assert log =~ "expected Module or {Module, opts}"
    assert [{Echo, []}] = Collector.plugins()
  end

  test "detach/0 removes every toolbar handler" do
    Collector.attach([Echo])

    Collector.detach()

    assert for(%{id: {Collector, _}} = handler <- :telemetry.list_handlers([]), do: handler) == []
  end
end
