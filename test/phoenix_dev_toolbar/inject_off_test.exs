defmodule PhoenixDevToolbar.InjectOffTest do
  # Changes global app env (inject) and uses the node global Store: never async.
  use ExUnit.Case, async: false

  import Phoenix.ConnTest
  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.EnvHelpers
  import PhoenixDevToolbar.PageHelpers, only: [browser_headers: 0, with_configured_plugins: 2]

  alias PhoenixDevToolbar.Report

  @endpoint DemoWeb.Endpoint

  setup do
    # Restores the plugins and resets the Store on exit.
    with_configured_plugins([], repos: [DemoWeb.FakeRepo])
    put_app_env(:inject, false)
  end

  test "a dead render, its connected mount and an event read as one page" do
    conn = get(browser_headers(), "/demo")
    refute html_response(conn, 200) =~ "data-pdt-sid"

    {:ok, host, _html} = live(conn)
    render_hook(host, "queries", %{"sql" => "SELECT 1", "count" => 2})

    sid = conn.private.phoenix_dev_toolbar.sid

    assert %{session: %{kind: :request}, queries: %{count: 2}} = Report.summary(sid)

    assert [%{callback: :handle_event, event: "queries"}] =
             Report.callbacks(sid, event: "queries")
  end
end
