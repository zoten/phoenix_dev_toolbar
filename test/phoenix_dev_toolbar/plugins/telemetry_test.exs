defmodule PhoenixDevToolbar.Plugins.TelemetryTest do
  # Telemetry handlers and the Store are node global.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import PhoenixDevToolbar.PageHelpers, only: [attach_plugins: 0]
  import PhoenixDevToolbar.ProcessHelpers

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Plugins.Telemetry
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.TestPlugins.Echo
  alias PhoenixDevToolbar.TestPlugins.Flipping

  defmodule Metrics do
    def metrics, do: [%{event_name: [:pdt_tel, :from_metrics, :stop]}]
  end

  setup do
    Store.reset()

    on_exit(fn ->
      attach_plugins()
      Store.reset()
    end)

    %Session{sid: sid} = Store.new_session(Session.new(:request))
    %{sid: sid}
  end

  defp attach(opts), do: Collector.attach([{Telemetry, opts}])

  defp telemetry_events(sid), do: for(%Event{plugin: :telemetry} = e <- Store.events(sid), do: e)

  describe "collect/3" do
    test "a span is one event with its duration, its start is never recorded", %{sid: sid} do
      # A :start edge listed in events: logs the span warning (tested below).
      capture_log(fn -> attach(prefixes: [[:pdt_tel]], events: [[:pdt_tel, :work, :start]]) end)

      {pid, _result} =
        tracked(sid, fn ->
          :telemetry.span([:pdt_tel, :work], %{}, fn -> {:ok, %{order: 42}} end)
        end)

      assert [%Event{kind: :span, duration: duration, data: data}] = telemetry_events(sid)
      assert is_integer(duration)
      assert data.name == [:pdt_tel, :work, :stop]
      assert data.metadata.order == "42"
      assert data.pid == inspect(pid)
    end

    defp nope, do: Process.get(:pdt_not_set, "nope")

    test "a span that raises is an exception event with its banner", %{sid: sid} do
      attach(events: [[:pdt_tel, :work, :stop]])

      tracked(sid, fn ->
        try do
          # Raised from a stdlib frame (test module frames are skipped), with
          # the input read at runtime: Elixir 1.17 warns on a literal.
          :telemetry.span([:pdt_tel, :work], %{}, fn -> String.to_integer(nope()) end)
        rescue
          ArgumentError -> :ok
        end
      end)

      assert [%Event{kind: :exception, data: data}] = telemetry_events(sid)
      assert data.error =~ "ArgumentError"
      assert [_frame | _] = data.stacktrace
      refute Map.has_key?(data.metadata, :stacktrace)
    end

    test "a plain event is a point with numeric measurements only", %{sid: sid} do
      attach(events: [[:pdt_tel, :cart, :add]])

      tracked(sid, fn ->
        :telemetry.execute([:pdt_tel, :cart, :add], %{count: 2, label: "x"}, %{sku: "A1"})
      end)

      assert [%Event{kind: :point, duration: nil, data: data}] = telemetry_events(sid)
      assert data.measurements == %{count: 2}
      assert data.metadata == %{sku: ~s("A1")}
    end

    test "a $callers child is attributed to its page", %{sid: sid} do
      attach(events: [[:pdt_tel, :cart, :add]])

      tracked(sid, fn ->
        Task.async(fn -> :telemetry.execute([:pdt_tel, :cart, :add], %{}, %{}) end)
        |> Task.await()
      end)

      assert [%Event{kind: :point}] = telemetry_events(sid)
    end

    test "an untracked process records nothing", %{sid: sid} do
      attach(events: [[:pdt_tel, :cart, :add]])

      in_process(fn -> :telemetry.execute([:pdt_tel, :cart, :add], %{}, %{}) end)

      assert telemetry_events(sid) == []
    end

    test "metadata values are bounded and redacted, heavy keys dropped", %{sid: sid} do
      attach(events: [[:pdt_tel, :big]])

      metadata = %{
        big: String.duplicate("x", 100_000),
        password: "hunter2",
        conn: %{huge: true}
      }

      tracked(sid, fn -> :telemetry.execute([:pdt_tel, :big], %{}, metadata) end)

      assert [%Event{data: %{metadata: stored}}] = telemetry_events(sid)
      refute Map.has_key?(stored, :conn)
      assert byte_size(stored.big) < 1_000
      assert stored.password == ~s("[REDACTED]")
    end

    test "metadata keeps at most 12 keys", %{sid: sid} do
      attach(events: [[:pdt_tel, :wide]])
      metadata = Map.new(1..40, &{&1, &1})

      tracked(sid, fn -> :telemetry.execute([:pdt_tel, :wide], %{}, metadata) end)

      assert [%Event{data: %{metadata: stored}}] = telemetry_events(sid)
      assert map_size(stored) == 12
    end

    test "a metadata allowlist keeps only its keys", %{sid: sid} do
      attach(events: [[:pdt_tel, :cart, :add]], metadata: [{[:pdt_tel], [:sku]}])

      tracked(sid, fn ->
        :telemetry.execute([:pdt_tel, :cart, :add], %{}, %{sku: "A1", user: "u"})
      end)

      assert [%Event{data: %{metadata: %{sku: ~s("A1")} = stored}}] = telemetry_events(sid)
      assert map_size(stored) == 1
    end

    test "odd but legal payloads are recorded and never quarantine the plugin", %{sid: sid} do
      attach(events: [[:pdt_tel, :odd], [:pdt_tel, :odd_span, :exception]])

      tracked(sid, fn ->
        # The handler is called directly with payloads :telemetry.execute/3 would refuse.
        [handler] = :telemetry.list_handlers([:pdt_tel, :odd])
        handler.function.([:pdt_tel, :odd], :not_a_map, [:not, :a, :map], handler.config)

        :telemetry.execute([:pdt_tel, :odd], %{}, %{
          "api_token" => "secret",
          "user" => "u",
          struct: URI.parse("http://x"),
          improper: [1 | 2]
        })

        :telemetry.execute([:pdt_tel, :odd_span, :exception], %{duration: 1}, %{})
      end)

      assert [point_a, point_b, exception] = telemetry_events(sid)
      assert point_a.data.metadata == %{} and point_a.data.measurements == %{}
      assert point_b.data.metadata[~s("api_token")] == ~s("[REDACTED]")
      assert point_b.data.metadata[~s("user")] == ~s("u")
      assert Map.has_key?(point_b.data.metadata, :improper)
      assert exception.kind == :exception and not Map.has_key?(exception.data, :error)
      refute Collector.quarantined?(Telemetry)
    end

    test "an exception with a malformed stacktrace is still recorded", %{sid: sid} do
      attach(events: [[:pdt_tel, :bad, :exception]])

      tracked(sid, fn ->
        :telemetry.execute([:pdt_tel, :bad, :exception], %{duration: 1}, %{
          kind: :error,
          reason: :boom,
          stacktrace: [:bad]
        })

        :telemetry.execute([:pdt_tel, :bad, :exception], %{duration: 1}, %{
          kind: :error,
          reason: :boom,
          stacktrace: :nope
        })
      end)

      assert [%Event{data: %{stacktrace: [_line]}}, %Event{data: %{stacktrace: []}}] =
               telemetry_events(sid)

      refute Collector.quarantined?(Telemetry)
    end

    test "a big value does not cut the small values next to it", %{sid: sid} do
      attach(events: [[:pdt_tel, :mixed]])
      big = for _ <- 1..50, do: Enum.to_list(1..50)

      tracked(sid, fn -> :telemetry.execute([:pdt_tel, :mixed], %{}, %{a: big, b: 1, c: "ok"}) end)

      assert [%Event{data: %{metadata: %{b: "1", c: ~s("ok")}}}] = telemetry_events(sid)
    end

    test "time stamps and the duration are not kept as measurements", %{sid: sid} do
      attach(events: [[:pdt_tel, :timed, :stop]])

      tracked(sid, fn ->
        :telemetry.execute(
          [:pdt_tel, :timed, :stop],
          %{duration: 5, monotonic_time: 1, system_time: 2, bytes: 10},
          %{}
        )
      end)

      assert [%Event{data: %{measurements: %{bytes: 10} = measurements}}] = telemetry_events(sid)
      assert map_size(measurements) == 1
    end

    test "the longest matching allowlist prefix wins", %{sid: sid} do
      attach(
        events: [[:pdt_tel, :cart, :add]],
        metadata: [{[:pdt_tel], [:user]}, {[:pdt_tel, :cart], [:sku]}]
      )

      tracked(sid, fn ->
        :telemetry.execute([:pdt_tel, :cart, :add], %{}, %{sku: "A1", user: "u"})
      end)

      assert [%Event{data: %{metadata: %{sku: ~s("A1")} = stored}}] = telemetry_events(sid)
      assert map_size(stored) == 1
    end
  end

  describe "attach" do
    test "a name another plugin collects is left to it, in any order" do
      for plugins <- [
            [Echo, {Telemetry, events: [[:pdt_test, :echo]]}],
            [{Telemetry, events: [[:pdt_test, :echo]]}, Echo]
          ] do
        Store.reset()
        %Session{sid: sid} = Store.new_session(Session.new(:request))
        Collector.attach(plugins)

        tracked(sid, fn -> :telemetry.execute([:pdt_test, :echo], %{}, %{value: 1}) end)

        assert [%Event{plugin: :echo}] = Store.events(sid)
      end
    end

    test "names come from a metrics module" do
      attach(prefixes: [[:pdt_tel]], metrics: Metrics)

      assert [_handler] = :telemetry.list_handlers([:pdt_tel, :from_metrics, :stop])
      assert [_handler] = :telemetry.list_handlers([:pdt_tel, :from_metrics, :exception])
    end

    test "names come from handlers attached elsewhere" do
      id = {__MODULE__, :elsewhere}
      :ok = :telemetry.attach(id, [:pdt_tel, :elsewhere], fn _, _, _, _ -> :ok end, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      attach(prefixes: [[:pdt_tel]])

      assert [_ours, _theirs] = :telemetry.list_handlers([:pdt_tel, :elsewhere])
    end

    test "excluded names are not attached" do
      attach(
        events: [[:pdt_tel, :kept], [:pdt_tel, :noisy, :tick]],
        exclude: [[:pdt_tel, :noisy]]
      )

      assert [_handler] = :telemetry.list_handlers([:pdt_tel, :kept])
      assert [] = :telemetry.list_handlers([:pdt_tel, :noisy, :tick])
    end

    test "names past max_events are dropped with a warning" do
      log = capture_log(fn -> attach(events: [[:pdt_tel, :a], [:pdt_tel, :b]], max_events: 1) end)

      assert log =~ "1 event name"
      assert [_handler] = :telemetry.list_handlers([:pdt_tel, :a])
      assert [] = :telemetry.list_handlers([:pdt_tel, :b])
    end
  end

  describe "refresh" do
    setup do
      id = {__MODULE__, :late}
      on_exit(fn -> :telemetry.detach(id) end)
      %{late: id}
    end

    defp attach_late(id),
      do: :ok = :telemetry.attach(id, [:pdt_tel, :late], fn _, _, _, _ -> :ok end, nil)

    test "picks up a handler attached after boot and records its event", %{sid: sid, late: id} do
      attach(prefixes: [[:pdt_tel]])
      assert [] = :telemetry.list_handlers([:pdt_tel, :late])
      attach_late(id)

      assert :ok = Collector.refresh(Telemetry)

      tracked(sid, fn -> :telemetry.execute([:pdt_tel, :late], %{}, %{}) end)
      assert [%Event{data: %{name: [:pdt_tel, :late]}}] = telemetry_events(sid)
    end

    test "keeps the other plugins' handlers and configs", %{late: id} do
      Collector.attach([Echo, {Telemetry, events: [[:pdt_tel, :kept]], prefixes: [[:pdt_tel]]}])
      [kept] = :telemetry.list_handlers([:pdt_tel, :kept])
      attach_late(id)

      :ok = Collector.refresh(Telemetry)

      assert [^kept] = :telemetry.list_handlers([:pdt_tel, :kept])
      assert [{Echo, _config}, {Telemetry, %{events: events}}] = Collector.plugins()
      assert [:pdt_tel, :late] in events

      assert [%{id: {Collector, [:pdt_test, :echo]}}] =
               :telemetry.list_handlers([:pdt_test, :echo])
    end

    test "a refresh after detach finds nothing attached and attaches nothing", %{late: id} do
      attach(prefixes: [[:pdt_tel]])
      attach_late(id)
      Collector.detach()

      assert {:error, :not_attached} = Collector.refresh(Telemetry)
      assert [] = for(%{id: {Collector, _}} = h <- :telemetry.list_handlers([]), do: h)
    end

    test "a refresh whose init fails keeps the previous events and configs" do
      Collector.attach([Flipping])
      before = Collector.plugins()
      Flipping.fail!()
      on_exit(&Flipping.reset/0)

      log = capture_log(fn -> assert {:error, :init_failed} = Collector.refresh(Flipping) end)

      assert log =~ "keeps its previous events"
      refute log =~ "is disabled"
      assert Collector.plugins() == before
      assert [_handler] = :telemetry.list_handlers([:pdt_test, :flipping])
    end

    test "a name no plugin wants anymore is detached, the others stay", %{late: id} do
      attach_late(id)
      attach(prefixes: [[:pdt_tel]], events: [[:pdt_tel, :kept]])
      assert [_, _] = :telemetry.list_handlers([:pdt_tel, :late])
      :telemetry.detach(id)

      :ok = Collector.refresh(Telemetry)

      assert [] = :telemetry.list_handlers([:pdt_tel, :late])
      assert [_handler] = :telemetry.list_handlers([:pdt_tel, :kept])
    end

    test "refresh_detached returns the refresh result" do
      Collector.attach([Echo])
      assert {:error, :not_attached} = Collector.refresh_detached(Telemetry, 1_000)
    end

    test "a plugin that is not attached is an error" do
      Collector.attach([Echo])
      assert {:error, :not_attached} = Collector.refresh(Telemetry)
    end

    test "after_boot refreshes once, in the background", %{late: id} do
      attach(prefixes: [[:pdt_tel]])
      attach_late(id)
      Telemetry.reset_after_boot()
      on_exit(&Telemetry.reset_after_boot/0)

      assert :ok = Telemetry.after_boot()

      wait_until(fn -> length(:telemetry.list_handlers([:pdt_tel, :late])) == 2 end)
    end

    test "after_boot spawns once until the next attach" do
      Collector.attach([Echo])
      on_exit(&Telemetry.reset_after_boot/0)

      assert :ok = Telemetry.after_boot()
      assert :persistent_term.get({Telemetry, :refreshed}, false)

      attach(events: [[:pdt_tel, :kept]])
      refute :persistent_term.get({Telemetry, :refreshed}, false)
    end
  end

  describe "init/1" do
    test "rejects malformed options with a message" do
      for opts <- [
            [events: [:not_a_name]],
            [prefixes: ["pdt"]],
            [exclude: :all],
            [exclude: [[]]],
            [prefixes: [[]]],
            [metadata: [{[], [:key]}]],
            [metrics: "Mod"],
            [attached: :yes],
            [metadata: [{[:pdt], ["key"]}]],
            [max_events: 0],
            [unknown: 1]
          ] do
        assert {:error, message} = Telemetry.init(opts), inspect(opts)
        assert message =~ "must be" or message =~ "unknown options"
      end
    end

    test "max_events: nil is the default" do
      assert {:ok, %{events: [[:pdt_tel, :a]]}} =
               Telemetry.init(events: [[:pdt_tel, :a]], max_events: nil)
    end

    test "events ending in :start are warned about as spans" do
      log =
        capture_log(fn ->
          assert {:ok, _config} =
                   Telemetry.init(events: [[:pdt_tel, :job, :start], [:pdt_tel, :plain]])
        end)

      assert log =~ "[:pdt_tel, :job, :start]"
      assert log =~ ":stop"
      refute log =~ "[:pdt_tel, :plain]"

      assert capture_log(fn -> Telemetry.init(events: [[:pdt_tel, :plain]]) end) == ""
    end

    test "badges say 1 span error, N span errors" do
      assert [_, %{text: "1 span error"}] = Telemetry.badges(%{events: 3, exceptions: 1})
      assert [_, %{text: "2 span errors"}] = Telemetry.badges(%{events: 3, exceptions: 2})
    end

    test "a metrics module that fails is a warning, not an error" do
      log = capture_log(fn -> assert {:ok, _config} = Telemetry.init(metrics: String) end)
      assert log =~ "metrics/0"
    end
  end
end
