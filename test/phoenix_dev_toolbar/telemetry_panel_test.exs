defmodule PhoenixDevToolbar.TelemetryPanelTest do
  # The Telemetry tab end to end: a real host LiveView emits a span and an
  # event, the plugin records them, the tab shows, filters and rescans.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.Plugins.Telemetry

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
  end
end
