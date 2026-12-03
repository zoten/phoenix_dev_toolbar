defmodule PhoenixDevToolbar.TelemetryRefreshTest do
  # The first tracked request refreshes the Telemetry plugin once: names a host
  # attached in its own start/2, after the toolbar attached, are found then.
  use ExUnit.Case, async: false

  import PhoenixDevToolbar.PageHelpers
  import PhoenixDevToolbar.ProcessHelpers, only: [wait_until: 1]

  alias PhoenixDevToolbar.Plugins.Telemetry

  @late [:pdt_refresh, :late]

  setup do
    with_configured_plugins([{Telemetry, prefixes: [[:pdt_refresh]]}])

    id = {__MODULE__, :late}
    on_exit(fn -> :telemetry.detach(id) end)
    %{late: id}
  end

  test "the first request attaches names that appeared after boot", %{late: id} do
    :ok = :telemetry.attach(id, @late, fn _, _, _, _ -> :ok end, nil)
    assert [_theirs] = :telemetry.list_handlers(@late)

    Telemetry.reset_after_boot()
    _ = visit("/demo")

    assert :ok = wait_until(fn -> length(:telemetry.list_handlers(@late)) == 2 end)
  end
end
