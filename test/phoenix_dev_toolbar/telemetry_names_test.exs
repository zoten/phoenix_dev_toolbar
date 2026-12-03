defmodule PhoenixDevToolbar.TelemetryNamesTest do
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.TelemetryNames

  defmodule Metrics do
    def metrics do
      [
        %{event_name: [:demo, :pricing, :stop], name: [:demo, :pricing, :stop, :duration]},
        %{event_name: [:vm, :memory], name: [:vm, :memory, :total]},
        %{name: [:no, :event_name]},
        %{event_name: "not a name"}
      ]
    end
  end

  defmodule SlowMetrics do
    def metrics, do: Process.sleep(:infinity)
  end

  defmodule RaisingMetrics do
    def metrics, do: raise("boom")
  end

  defp resolve(opts, sources \\ []), do: TelemetryNames.resolve(opts, sources)

  describe "resolve/2" do
    test "keeps explicit events, in order, and matches prefixes against the sources" do
      sources = [[:demo, :cart, :add], [:other, :thing], [:demo, :search]]

      assert {[[:my, :event], [:demo, :cart, :add], [:demo, :search]], 0} =
               resolve([events: [[:my, :event]], prefixes: [[:demo]]], sources)
    end

    test "a span edge resolves to its stop and exception, never its start" do
      assert {[[:demo, :pricing, :stop], [:demo, :pricing, :exception]], 0} =
               resolve(events: [[:demo, :pricing, :start]])

      assert {[[:demo, :pricing, :stop], [:demo, :pricing, :exception]], 0} =
               resolve([prefixes: [[:demo]]], [[:demo, :pricing, :stop]])
    end

    test "names are attached once" do
      assert {[[:demo, :a]], 0} =
               resolve([events: [[:demo, :a]], prefixes: [[:demo]]], [[:demo, :a], [:demo, :a]])
    end

    test "deny prefixes filter prefix matches but not explicit events" do
      sources = [[:vm, :memory], [:phoenix, :endpoint, :stop], [:telemetry_poller, :x]]

      assert {[], 0} = resolve([prefixes: [[]]], sources)

      assert {[[:phoenix, :router_dispatch, :stop], [:phoenix, :router_dispatch, :exception]], 0} =
               resolve(events: [[:phoenix, :router_dispatch, :stop]])
    end

    test "the toolbar's own events are never attached, even when listed" do
      assert {[], 0} = resolve(events: [[:phoenix_dev_toolbar, :store, :trim]])
    end

    test "exclude drops exact names and prefixes, from events and matches alike" do
      sources = [[:demo, :noisy, :tick], [:demo, :cart, :add]]

      assert {[[:demo, :cart, :add]], 0} =
               resolve(
                 [
                   events: [[:demo, :skip]],
                   prefixes: [[:demo]],
                   exclude: [[:demo, :noisy], [:demo, :skip]]
                 ],
                 sources
               )
    end

    test "a span counts once against max_events" do
      assert {[[:x, :stop], [:x, :exception]], 1} =
               resolve(events: [[:x, :start], [:x, :stop], [:y]], max_events: 1)
    end

    test "max_events caps the list and reports how many were dropped" do
      events = for i <- 1..5, do: [:demo, :"e#{i}"]

      assert {[[:demo, :e1], [:demo, :e2]], 3} = resolve(events: events, max_events: 2)
    end

    test "max_events: nil is the default" do
      assert {[[:demo, :e1]], 0} = resolve(events: [[:demo, :e1]], max_events: nil)
    end

    test "malformed source names are ignored" do
      assert {[[:demo, :ok]], 0} =
               resolve([prefixes: [[:demo]]], [[], "demo", [:demo, "x"], [:demo, :ok]])
    end
  end

  describe "metric_names/1" do
    test "reads event names from a metrics module, skipping metrics without one" do
      assert {:ok, [[:demo, :pricing, :stop], [:vm, :memory]]} =
               TelemetryNames.metric_names(Metrics)
    end

    test "a metrics/0 that raises is an error, not a crash" do
      assert {:error, message} = TelemetryNames.metric_names(RaisingMetrics)
      assert message =~ "boom"
    end

    test "a metrics/0 that does not return in time is an error" do
      assert {:error, message} = TelemetryNames.metric_names(SlowMetrics, 50)
      assert message =~ "did not return"
    end

    test "a module without metrics/0 is an error" do
      assert {:error, _message} = TelemetryNames.metric_names(String)
      assert {:error, _message} = TelemetryNames.metric_names(DoesNotExist.Metrics)
    end
  end

  describe "attached_names/0" do
    test "lists names other handlers are attached to" do
      id = {__MODULE__, make_ref()}
      :ok = :telemetry.attach(id, [:demo, :attached, :probe], fn _, _, _, _ -> :ok end, nil)
      on_exit(fn -> :telemetry.detach(id) end)

      assert [:demo, :attached, :probe] in TelemetryNames.attached_names()
    end
  end
end
