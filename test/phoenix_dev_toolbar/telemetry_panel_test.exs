defmodule PhoenixDevToolbar.TelemetryPanelTest do
  # The Telemetry tab end to end: a real host LiveView emits a span and an
  # event, the plugin records them, the tab shows, filters and rescans.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers

  import PhoenixDevToolbar.ProcessHelpers, only: [wait_until: 1]

  alias PhoenixDevToolbar.Plugins.Telemetry
  alias PhoenixDevToolbar.TelemetryDiscovery, as: Discovery

  @insert_job [:oban, :engine, :insert_job, :stop]

  setup do
    with_configured_plugins([{Telemetry, events: [@insert_job], prefixes: [[:pdt_tel_panel]]}])

    id = {__MODULE__, :late}
    on_exit(fn -> :telemetry.detach(id) end)
    %{late: id}
  end

  defp enqueue(host),
    do: render_hook(host, "enqueue", %{"worker" => "DemoWorker", "queue" => "default"})

  test "the tab lists the page's spans with their metadata and a badge" do
    {host, sid} = visit("/demo")
    panel = open_tab(sid, "telemetry")

    enqueue(host)
    flush(panel)

    assert has_element?(
             panel,
             ~s(#pdt-telemetry-events [data-pdt-row="telemetry"][data-pdt-kind="span"][data-pdt-name="oban.engine.insert_job.stop"])
           )

    assert has_element?(panel, "#pdt-telemetry-events details dt", "engine")
    assert has_element?(panel, "#pdt-telemetry-attached", "2 names attached")
    assert has_element?(panel, ~s([data-pdt-level="info"]), "1 telemetry")
  end

  test "the name filter narrows the rows and clearing it brings them back" do
    {host, sid} = visit("/demo")
    panel = open_tab(sid, "telemetry")
    enqueue(host)
    flush(panel)

    panel |> form("#pdt-telemetry-filter", %{"name" => "checkout"}) |> render_change()
    refute has_element?(panel, ~s([data-pdt-row="telemetry"]))

    panel |> form("#pdt-telemetry-filter", %{"name" => "insert_job"}) |> render_change()
    assert has_element?(panel, ~s([data-pdt-row="telemetry"]))
  end

  test "an active filter applies to events that arrive after it" do
    {host, sid} = visit("/demo")
    panel = open_tab(sid, "telemetry")
    panel |> form("#pdt-telemetry-filter", %{"name" => "checkout"}) |> render_change()

    enqueue(host)
    flush(panel)
    refute has_element?(panel, ~s([data-pdt-row="telemetry"]))

    panel |> form("#pdt-telemetry-filter", %{"name" => ""}) |> render_change()

    assert [_row] =
             panel
             |> render()
             |> LazyHTML.from_fragment()
             |> LazyHTML.query(~s([data-pdt-row="telemetry"]))
             |> Enum.to_list()
  end

  test "the attached count reads the names a refresh made elsewhere", %{late: id} do
    :ok = :telemetry.attach(id, [:pdt_tel_panel, :late], fn _, _, _, _ -> :ok end, nil)
    :ok = PhoenixDevToolbar.Collector.refresh(Telemetry)

    panel = open_tab("/demo", "telemetry")

    assert has_element?(panel, "#pdt-telemetry-attached", "3 names attached")
  end

  test "Rescan attaches names found since boot", %{late: id} do
    {_host, sid} = visit("/demo")
    panel = open_tab(sid, "telemetry")
    assert has_element?(panel, "#pdt-telemetry-attached", "2 names attached")

    :ok = :telemetry.attach(id, [:pdt_tel_panel, :late], fn _, _, _, _ -> :ok end, nil)
    panel |> element("#pdt-telemetry-rescan") |> render_click()
    render_async(panel)

    assert has_element?(panel, "#pdt-telemetry-rescan-done")
    assert has_element?(panel, "#pdt-telemetry-attached", "3 names attached")
    assert [_theirs, _ours] = :telemetry.list_handlers([:pdt_tel_panel, :late])

    panel |> form("#pdt-telemetry-filter", %{"name" => "x"}) |> render_change()
    refute has_element?(panel, "#pdt-telemetry-rescan-done")
  end

  test "the attached names are listed, bounded, in a details" do
    panel = open_tab("/demo", "telemetry")

    assert has_element?(
             panel,
             "#pdt-telemetry-attached-names code",
             "oban.engine.insert_job.stop"
           )

    refute has_element?(panel, "#pdt-telemetry-attached[title]")
  end

  test "names another plugin collects are counted apart, not as attached" do
    with_configured_plugins([
      PhoenixDevToolbar.TestPlugins.Echo,
      {Telemetry, events: [@insert_job, [:pdt_test, :echo]]}
    ])

    panel = open_tab("/demo", "telemetry")

    assert has_element?(panel, "#pdt-telemetry-attached", "2 names attached")
    assert has_element?(panel, "#pdt-telemetry-attached-other", "1 shown in other tabs")
  end

  test "a filter that matches nothing says so and can be cleared" do
    {host, sid} = visit("/demo")
    panel = open_tab(sid, "telemetry")
    enqueue(host)
    flush(panel)

    panel |> form("#pdt-telemetry-filter", %{"name" => "checkout"}) |> render_change()
    assert has_element?(panel, "#pdt-telemetry-empty #pdt-telemetry-filter-clear")
    assert has_element?(panel, "#pdt-telemetry-empty code", "checkout")

    panel |> element("#pdt-telemetry-filter-clear") |> render_click()
    assert has_element?(panel, ~s([data-pdt-row="telemetry"]))
    refute has_element?(panel, "#pdt-telemetry-filter-clear")
    assert has_element?(panel, "#pdt-telemetry-events-heading", "Events")
  end

  defp listed?(%{names: names}, name), do: Enum.any?(names, &match?({^name, _}, &1))
  defp listed?(nil, _name), do: false

  describe "discovery" do
    @describetag :trace_sessions

    setup do
      on_exit(&Telemetry.reset_pins/0)
    end

    test "finds the page's events, attaches one and prints the config" do
      {host, sid} = visit("/demo")
      panel = open_tab(sid, "telemetry")

      panel |> element("#pdt-telemetry-discover") |> render_click()
      assert has_element?(panel, "#pdt-telemetry-discovery-running")

      render_hook(host, "echo", %{"value" => "one"})
      render_hook(host, "echo", %{"value" => "two"})
      wait_until(fn -> {[:pdt_test, :echo], 2} in Discovery.status(panel.pid).names end)
      panel |> element("#pdt-telemetry-discovery-stop") |> render_click()

      assert has_element?(
               panel,
               ~s|[data-pdt-row="discovered"][data-pdt-name="pdt_test.echo"][data-pdt-count="2"]:not([data-pdt-pinned])|
             )

      assert has_element?(panel, "#pdt-telemetry-config", "[[:pdt_test, :echo]]")
      refute has_element?(panel, ~s([data-pdt-name^="phoenix."]))
      assert has_element?(panel, "#pdt-telemetry-discovery-covered li code")

      panel |> element(~s([data-pdt-name="pdt_test.echo"] button)) |> render_click()
      render_async(panel)

      assert has_element?(panel, ~s([data-pdt-name="pdt_test.echo"][data-pdt-pinned]))
      refute has_element?(panel, "#pdt-telemetry-rescan-done")
      refute has_element?(panel, "#pdt-telemetry-pin-all")
      assert [:pdt_test, :echo] in Telemetry.pins()

      render_hook(host, "echo", %{"value" => "three"})
      flush(panel)
      assert has_element?(panel, ~s([data-pdt-row="telemetry"][data-pdt-name="pdt_test.echo"]))
    end

    test "a pinned name that exclude: drops says it is not attached" do
      with_configured_plugins([{Telemetry, exclude: [[:pdt_test, :echo]]}])
      {host, sid} = visit("/demo")
      panel = open_tab(sid, "telemetry")

      panel |> element("#pdt-telemetry-discover") |> render_click()
      render_hook(host, "echo", %{"value" => "one"})
      wait_until(fn -> Discovery.status(panel.pid) |> listed?([:pdt_test, :echo]) end)
      panel |> element("#pdt-telemetry-discovery-stop") |> render_click()

      panel |> element(~s([data-pdt-name="pdt_test.echo"] button)) |> render_click()
      render_async(panel)

      assert has_element?(panel, ~s([data-pdt-name="pdt_test.echo"][data-pdt-held]))
      assert has_element?(panel, ~s([data-pdt-name="pdt_test.echo"]), "not attached: max_events")
    end

    test "Detach drops a pin from the same button, Clear drops the list" do
      {host, sid} = visit("/demo")
      panel = open_tab(sid, "telemetry")
      panel |> element("#pdt-telemetry-discover") |> render_click()
      render_hook(host, "echo", %{"value" => "one"})
      wait_until(fn -> Discovery.status(panel.pid) |> listed?([:pdt_test, :echo]) end)
      panel |> element("#pdt-telemetry-discovery-stop") |> render_click()

      assert has_element?(panel, "#pdt-telemetry-row-action-0", "Attach")
      panel |> element("#pdt-telemetry-row-action-0") |> render_click()
      render_async(panel)
      assert has_element?(panel, "#pdt-telemetry-row-action-0", "Detach")

      panel |> element("#pdt-telemetry-row-action-0") |> render_click()
      render_async(panel)
      assert has_element?(panel, "#pdt-telemetry-row-action-0", "Attach")
      refute has_element?(panel, "[data-pdt-pinned]")
      assert [] = Telemetry.pins()

      panel |> element("#pdt-telemetry-discovery-clear") |> render_click()
      refute has_element?(panel, "#pdt-telemetry-discovered")
      refute has_element?(panel, "#pdt-telemetry-discovery-running")
    end

    test "a configured name shows only the attached tag and stays out of the config" do
      {host, sid} = visit("/demo")
      panel = open_tab(sid, "telemetry")
      panel |> element("#pdt-telemetry-discover") |> render_click()
      enqueue(host)
      wait_until(fn -> Discovery.status(panel.pid) |> listed?(@insert_job) end)
      panel |> element("#pdt-telemetry-discovery-stop") |> render_click()

      assert has_element?(panel, ~s([data-pdt-row="discovered"][data-pdt-pinned]), "attached")
      refute has_element?(panel, ~s([data-pdt-row="discovered"] button))
      refute has_element?(panel, "#pdt-telemetry-pin-all")
      refute has_element?(panel, "#pdt-telemetry-config")
    end

    test "a span's edges collapse into one row that pins its :stop" do
      {host, sid} = visit("/demo")
      panel = open_tab(sid, "telemetry")
      panel |> element("#pdt-telemetry-discover") |> render_click()

      run_in(host, fn -> :telemetry.span([:pdt_test, :job], %{}, fn -> {:ok, %{}} end) end)
      run_in(host, fn -> :telemetry.span([:pdt_test, :job], %{}, fn -> {:ok, %{}} end) end)

      run_in(host, fn ->
        try do
          :telemetry.span([:pdt_test, :job], %{}, fn -> raise "boom" end)
        rescue
          _ -> :ok
        end
      end)

      wait_until(fn ->
        {[:pdt_test, :job, :exception], 1} in Discovery.status(panel.pid).names
      end)

      panel |> element("#pdt-telemetry-discovery-stop") |> render_click()

      row = ~s([data-pdt-row="discovered"][data-pdt-name="pdt_test.job"][data-pdt-span])
      assert has_element?(panel, row <> ~s([data-pdt-count="3"][data-pdt-errors="1"]))
      assert has_element?(panel, row, "1 error")
      refute has_element?(panel, ~s([data-pdt-name="pdt_test.job.stop"]))
      assert has_element?(panel, "#pdt-telemetry-config", "[[:pdt_test, :job, :stop]]")

      panel |> element(row <> " button") |> render_click()
      render_async(panel)
      assert has_element?(panel, row <> "[data-pdt-pinned]")
      assert [:pdt_test, :job, :stop] in Telemetry.pins()
    end

    defp run_in(host, fun) do
      :sys.replace_state(host.pid, fn state ->
        fun.()
        state
      end)
    end
  end
end
