defmodule PhoenixDevToolbar.MessageTracerTest do
  @moduledoc false
  # `handle_info` and `handle_async` timed by a trace session (ADR 19). One
  # tracer on the node: not async.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers
  import PhoenixDevToolbar.ProcessHelpers

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.MessageTracer
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.Store

  @traced {Plugins.LiveView, trace_messages: true}
  @flooded {MessageTracer, :flooded}
  @active {MessageTracer, :active}

  defp traced(_context) do
    :ok = with_plugins([@traced])
  end

  defp open(path \\ "/demo/messages") do
    {host, _sid} = visit(path)
    # The tracer has taken the LiveView in (a cast).
    _ = :sys.get_state(MessageTracer)
    %{host: host, sid: Store.sid_for_pid(host.pid)}
  end

  # The LiveView handled everything sent to it, and the tracer what it traced.
  defp settle(host) do
    _ = render(host)
    delivered(host.pid)
  end

  # A LiveView that stops: its DOWN, then the tracer's own round trip for it.
  defp gone(pid) do
    ref = Process.monitor(pid)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}
    wait_until(fn -> not Map.has_key?(:sys.get_state(MessageTracer).pids, pid) end)
  end

  defp messages(sid),
    do: for(%Event{plugin: :live_view_message} = event <- Store.events(sid), do: event)

  defp tags(sid), do: Enum.map(messages(sid), & &1.data.message)

  defp session_of_tracer, do: :sys.get_state(MessageTracer).session

  defp own_tracer(opts) do
    # A tracer with injected options, the supervisor's one back on exit.
    own_copy!(Supervisor.child_spec({MessageTracer, opts}, []))
  end

  # Through a variable: OTP 26 has no :trace module, and must compile cleanly.
  defp trace_mod, do: :trace

  test "LiveView still has the two traced functions" do
    for {{module, function, arity}, _spec} <- MessageTracer.patterns() do
      assert Code.ensure_loaded?(module)

      assert {function, arity} in module.module_info(:functions),
             "phoenix_live_view no longer has #{inspect(module)}.#{function}/#{arity}: " <>
               "the message tracer records nothing (ADR 19)"
    end
  end

  describe "with trace_messages" do
    @describetag :trace_sessions

    setup :traced

    test "both patterns match on the installed LiveView" do
      session = trace_mod().session_create(:pdt_test, self(), [])
      on_exit(fn -> trace_mod().session_destroy(session) end)

      for {mfa, spec} <- MessageTracer.patterns() do
        {module, _function, _arity} = mfa
        Code.ensure_loaded!(module)
        assert trace_mod().function(session, mfa, spec, [:local]) == 1, inspect(mfa)
      end

      assert session_of_tracer()
    end

    test "each message is one event, with its tag and its duration" do
      %{host: host, sid: sid} = open()
      before = System.system_time(:microsecond)

      send(host.pid, :tick)
      send(host.pid, {:busy, 30})
      send(host.pid, %Phoenix.Socket.Broadcast{topic: "t", event: "new_post", payload: %{}})
      settle(host)

      assert [tick, busy, post] = messages(sid)
      assert tags(sid) == [":tick", "{:busy, ...}", ~s("new_post")]

      for event <- [tick, busy, post] do
        assert %Event{kind: :message, span: nil} = event
        assert event.at >= before and event.at <= System.system_time(:microsecond)

        assert %{
                 callback: :handle_info,
                 component: nil,
                 async_ref: nil,
                 async_kind: nil,
                 crashed?: false,
                 skipped: 0
               } = event.data

        assert event.data.pid == host.pid
      end

      assert busy.duration >= 30_000
      assert tick.duration < busy.duration
    end

    test "a tag is bounded, and anything else is other" do
      %{host: host, sid: sid} = open()
      long = String.duplicate("é", 500)

      send(host.pid, %{event: long})
      send(host.pid, %{event: <<255, 254>>})
      send(host.pid, %URI{})
      send(host.pid, %{__struct__: MyStruct, event: Map.new(1..1000, &{&1, &1})})
      send(host.pid, "text")
      send(host.pid, {"not", :atom})
      send(host.pid, {})
      settle(host)

      assert [long_tag, invalid | others] = tags(sid)
      assert long_tag == inspect(String.duplicate("é", 64))
      assert String.valid?(invalid)
      assert others == ["other", "other", "other", "other", "other"]
    end

    test "no trace message grows with the message or the assigns" do
      %{host: host} = open()
      send(host.pid, {:fill, 100_000})
      settle(host)

      session = trace_mod().session_create(:pdt_test, self(), [])
      on_exit(fn -> trace_mod().session_destroy(session) end)

      for {mfa, spec} <- MessageTracer.patterns(),
          do: 1 = trace_mod().function(session, mfa, spec, [:local])

      1 = trace_mod().process(session, host.pid, true, MessageTracer.flags())
      big = Enum.to_list(1..100_000)

      send(host.pid, {:saved, big})
      send(host.pid, %{event: String.duplicate("x", 100_000), payload: big})
      send(host.pid, %{__struct__: MyStruct, event: Map.new(big, &{&1, &1})})
      send(host.pid, big)
      _ = render(host)
      ref = trace_mod().delivered(session, host.pid)
      pid = host.pid
      assert_receive {:trace_delivered, ^pid, ^ref}

      received =
        for _ <- 1..8 do
          assert_receive message when elem(message, 0) == :trace_ts
          message
        end

      for message <- received, do: assert(:erts_debug.flat_size(message) <= 50)
    end

    test "a handle_async carries the ref its starting event stored" do
      :ok = Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:probe")
      :ok = with_plugins([{Plugins.Ecto, repos: [DemoWeb.SQLiteRepo]}, @traced])
      %{host: host, sid: sid} = open("/demo/interaction")

      render_hook(host, "reference", %{})
      _ = render_async(host)
      render_hook(host, "assign", %{})
      _ = render_async(host)
      host |> element("#component-load") |> render_click()
      _ = render_async(host)
      settle(host)

      started =
        for %Event{kind: :callback, data: %{callback: :handle_event} = data} <- Store.events(sid),
            do: data

      assert [reference, assign, component] = started
      asyncs = for %Event{data: %{callback: :handle_async} = data} <- messages(sid), do: data

      assert [
               %{message: ":load", async_kind: :start, component: nil},
               %{message: ":rows", async_kind: :assign, component: nil},
               %{async_kind: :start, component: DemoWeb.InteractionComponent}
             ] = asyncs

      assert Enum.map(asyncs, &[&1.async_ref]) ==
               Enum.map([reference, assign, component], & &1.async_refs)

      # The broadcast of "reference".
      assert ":reload" in tags(sid)
    end

    test "a crash inside a message is recorded as crashed" do
      Process.flag(:trap_exit, true)
      %{host: host, sid: sid} = open()

      capture_log(fn ->
        send(host.pid, :crash)
        gone(host.pid)
      end)

      assert [%Event{data: %{message: ":crash", crashed?: true}} = crashed] = messages(sid)
      assert crashed.duration >= 0
    end

    test "a LiveView killed in a message is recorded as crashed" do
      Process.flag(:trap_exit, true)
      %{host: host, sid: sid} = open()
      pid = host.pid

      capture_log(fn ->
        send(pid, {:busy, 60_000})
        wait_until(fn -> :sys.get_state(MessageTracer).pids[pid].open != nil end)
        Process.exit(pid, :kill)
        gone(pid)
      end)

      assert [%Event{data: %{message: "{:busy, ...}", crashed?: true}}] = messages(sid)
    end

    test "a LiveView that stops right after a message did not crash in it" do
      Process.flag(:trap_exit, true)
      %{host: host, sid: sid} = open()
      pid = host.pid

      send(pid, :leave)
      gone(pid)

      assert [%Event{data: %{message: ":leave", crashed?: false}}] = messages(sid)
    end

    test "50 messages a second are recorded, the rest counted" do
      %{host: host, sid: sid} = open()

      for _ <- 1..200, do: send(host.pid, :tick)
      settle(host)

      assert length(messages(sid)) == 50

      # The next second, without waiting for it.
      :sys.replace_state(MessageTracer, fn state ->
        update_in(state.pids[host.pid].window, fn window ->
          window - System.convert_time_unit(2, :second, :native)
        end)
      end)

      send(host.pid, :tock)
      settle(host)

      assert [%Event{data: %{message: ":tock", skipped: 150}}] = Enum.drop(messages(sid), 50)
    end

    test "messages leave the page's queries their whole budget" do
      %{host: host, sid: sid} = open()
      second = System.monotonic_time(:second)
      for _ <- 1..60, do: send(host.pid, :tick)
      settle(host)

      # The mount's own events took a few of the 200; 50 messages would not fit.
      for _ <- 1..170,
          do: assert(Store.insert(sid, Event.new(:ecto, :query, %{}), second) == :ok)

      assert {:ok, %{dropped: 0}} = Store.session(sid)
    end

    test "100 messages a second are recorded for one page, whatever its processes" do
      pages = for _ <- 1..4, do: open()
      [%{sid: sid} | _] = pages

      # Four LiveViews of one page, as nested ones are.
      place = %{view: DemoWeb.MessageLive, nested?: true}
      for %{host: host} <- pages, do: MessageTracer.watch(host.pid, sid, place)
      _ = :sys.get_state(MessageTracer)
      for %{host: host} <- pages, _ <- 1..40, do: send(host.pid, :tick)
      for %{host: host} <- pages, do: settle(host)

      assert length(messages(sid)) == 100

      skipped = for {_pid, entry} <- :sys.get_state(MessageTracer).pids, do: entry.skipped
      recorded = for event <- messages(sid), do: event.data.skipped
      assert Enum.sum(skipped) + Enum.sum(recorded) == 60
      # The windows of the pages they left are gone.
      assert Map.keys(:sys.get_state(MessageTracer).sids) == [sid]
    end

    test "attaching again restores a pattern a module reload dropped" do
      %{host: host, sid: sid} = open()
      session = session_of_tracer()
      [{mfa, _spec} | _] = MessageTracer.patterns()
      _ = trace_mod().function(session, mfa, false, [:local])
      send(host.pid, :unseen)
      settle(host)

      :ok = Collector.attach([@traced])
      send(host.pid, :seen)
      settle(host)
      assert tags(sid) == [":seen"]
    end

    test "messages past their cap do not count as the session's trimmed events" do
      limits = Store.limits()
      on_exit(fn -> Store.put_limits(limits) end)
      Store.put_limits(max_events: 5)
      %{host: host, sid: sid} = open()

      for _ <- 1..40, do: send(host.pid, :tick)
      settle(host)
      _ = :sys.get_state(Store)

      assert {:ok, %{trimmed: 0}} = Store.session(sid)
      assert Store.plugin_counts(sid).live_view_message.trimmed > 0
    end

    test "at most 20 LiveViews are traced, the oldest leaves" do
      [oldest | _] = pages = for _ <- 1..21, do: open()

      pids = :sys.get_state(MessageTracer).pids
      assert map_size(pids) == 20
      refute Map.has_key?(pids, oldest.host.pid)

      newest = List.last(pages)
      send(oldest.host.pid, :tick)
      send(newest.host.pid, :tick)
      settle(oldest.host)
      settle(newest.host)

      assert messages(oldest.sid) == []
      assert tags(newest.sid) == [":tick"]
    end

    defp flood(host) do
      capture_log(fn ->
        :sys.suspend(MessageTracer)
        for _ <- 1..8000, do: send(host.pid, :tick)
        _ = render(host)
        :sys.resume(MessageTracer)
        _ = :sys.get_state(MessageTracer)
      end)
    end

    # The end of the pause, without waiting for it.
    defp resume do
      %{paused: {{_timer, ref}, _watched}} = :sys.get_state(MessageTracer)
      send(MessageTracer, {:resume, ref})
      _ = :sys.get_state(MessageTracer)
    end

    test "a flood pauses the tracing, then the same and the new pages are traced" do
      own_tracer([])
      attach_plugins([@traced])
      %{host: host, sid: sid} = open()

      assert flood(host) =~ "message tracing paused: more than 10000 trace messages waiting"
      assert %{session: nil} = :sys.get_state(MessageTracer)
      # Attaching again does not end the pause.
      attach_plugins([@traced])
      assert session_of_tracer() == nil

      mounted = open()
      before = length(messages(sid))
      _ = resume()

      send(host.pid, :tock)
      send(mounted.host.pid, :tock)
      settle(host)
      settle(mounted.host)
      assert Enum.drop(tags(sid), before) == [":tock"]
      assert tags(mounted.sid) == [":tock"]
    end

    test "a pause that ends without a session leaves nothing on" do
      [{_mfa, spec}, async] = MessageTracer.patterns()
      own_tracer([])
      attach_plugins([@traced])
      %{host: host} = open()
      _ = flood(host)

      :sys.replace_state(MessageTracer, fn state ->
        %{state | patterns: [{{Phoenix.LiveView.Channel, :renamed, 2}, spec}, async]}
      end)

      assert capture_log(&resume/0) =~ "matches no function"
      refute MessageTracer.tracing?()
    end

    test "turning the option off ends a pause" do
      own_tracer([])
      attach_plugins([@traced])
      %{host: host} = open()
      _ = flood(host)

      attach_plugins([Plugins.LiveView])
      assert %{paused: nil, session: nil} = :sys.get_state(MessageTracer)
      refute :persistent_term.get(@active, false)
    end

    test "the third flood stops the tracing until the next boot, with one line" do
      on_exit(fn -> :persistent_term.erase(@flooded) end)
      own_tracer([])
      attach_plugins([@traced])
      %{host: host, sid: sid} = open()
      _ = flood(host)
      _ = resume()
      _ = flood(host)
      _ = resume()

      assert flood(host) =~ "message tracing stopped: more than 10000 trace messages waiting"
      assert %{session: nil, pids: pids} = :sys.get_state(MessageTracer)
      assert pids == %{}
      refute :persistent_term.get(@active, false)

      assert Process.info(Process.whereis(MessageTracer), :message_queue_len) ==
               {:message_queue_len, 0}

      assert length(messages(sid)) <= 150
      assert capture_log(fn -> attach_plugins([@traced]) end) == ""
      assert session_of_tracer() == nil
    end

    test "turning the option off or detaching destroys the session" do
      assert session_of_tracer()

      :ok = with_plugins([Plugins.LiveView])
      assert session_of_tracer() == nil
      refute :persistent_term.get(@active, false)

      :ok = with_plugins([@traced])
      assert session_of_tracer()
      :ok = Collector.detach()
      assert session_of_tracer() == nil
    end

    test "attaching again keeps the traced pages" do
      %{host: host, sid: sid} = open()

      :ok = Collector.attach([@traced])
      :ok = Collector.refresh(Plugins.LiveView)

      send(host.pid, :tick)
      settle(host)
      assert tags(sid) == [":tick"]
    end

    test "a tracer that dies leaves no session, and is off until attached again" do
      tracer = own_tracer([])
      attach_plugins([@traced])
      %{host: host} = open()
      assert [phoenix_dev_toolbar_messages: _] = trace_mod().session_info(host.pid)

      ref = Process.monitor(tracer)
      Process.exit(tracer, :kill)
      assert_receive {:DOWN, ^ref, :process, ^tracer, :killed}
      wait_until(fn -> Process.whereis(MessageTracer) not in [nil, tracer] end)

      assert session_of_tracer() == nil
      refute :persistent_term.get(@active, false)
      wait_until(fn -> trace_mod().session_info(host.pid) == [] end)

      attach_plugins([@traced])
      assert session_of_tracer()
    end

    test "a pattern that matches no function logs one line and opens no session" do
      [{_mfa, spec}, async] = MessageTracer.patterns()
      renamed = {{Phoenix.LiveView.Channel, :renamed_handle_info, 2}, spec}
      own_tracer(patterns: [renamed, async])

      log = capture_log(fn -> attach_plugins([@traced]) end)

      assert log =~
               "message tracing is off: Phoenix.LiveView.Channel.renamed_handle_info/2 " <>
                 "matches no function"

      assert session_of_tracer() == nil
      assert capture_log(fn -> attach_plugins([@traced]) end) == ""
    end
  end

  describe "without trace sessions (OTP 26)" do
    test "the option logs one line and everything else works" do
      own_tracer(available?: false)

      log = capture_log(fn -> :ok = with_plugins([@traced]) end)

      assert log =~ "trace_messages: true needs OTP 27+"
      assert capture_log(fn -> attach_plugins([@traced]) end) == ""
      assert session_of_tracer() == nil

      %{host: host, sid: sid} = open()
      send(host.pid, :tick)
      _ = render(host)
      assert messages(sid) == []
      assert Enum.any?(Store.events(sid), &(&1.kind == :callback))
    end
  end

  describe "off, the default" do
    test "no session, and a mount sends the tracer nothing" do
      :ok = with_plugins([Plugins.LiveView])
      assert session_of_tracer() == nil

      :sys.suspend(MessageTracer)
      on_exit(fn -> :sys.resume(MessageTracer) end)
      {_host, _sid} = visit("/demo/messages")

      assert Process.info(Process.whereis(MessageTracer), :message_queue_len) ==
               {:message_queue_len, 0}
    end

    test "a value that is not a boolean is off, with one warning" do
      log =
        capture_log(fn ->
          :ok = with_plugins([{Plugins.LiveView, trace_messages: "yes"}])
        end)

      assert log =~ ~s(trace_messages must be true or false, got: "yes": message tracing is off)
      assert session_of_tracer() == nil
    end

    test "the message events' plugin id is reserved" do
      assert :live_view_message in PhoenixDevToolbar.Plugin.reserved_ids()
    end
  end
end
