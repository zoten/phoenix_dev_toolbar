defmodule PhoenixDevToolbar.Mcp.PageInteractionTest do
  @moduledoc false
  # The `page_interaction` tool (ADR 15) on a real LiveView.
  use ExUnit.Case, async: false

  import Phoenix.LiveViewTest
  import PhoenixDevToolbar.McpHelpers
  import PhoenixDevToolbar.PageHelpers

  alias PhoenixDevToolbar.Mcp.Tools

  @opts [base_url: "http://localhost:4000/__pdt"]

  setup context do
    :ok = sqlite_plugins(context)
  end

  defp click(event) do
    {host, sid} = visit("/demo/interaction")
    render_hook(host, event, %{})
    _ = render_async(host)
    _ = render(host)
    sid
  end

  defp call_error(args) do
    assert {:error, message} = Tools.call("page_interaction", args, @opts)
    message
  end

  test "the queries of one event, as JSON through the endpoint" do
    sid = click("reference")

    result = mcp_call("page_interaction", %{"sid" => sid, "quiet_ms" => 10_000})

    assert %{
             "sid" => ^sid,
             "event" => "reference",
             "view" => "DemoWeb.InteractionLive",
             "total" => %{"count" => 5},
             "callback" => %{"count" => 2},
             "tasks" => %{"count" => 1, "started" => 1},
             "inferred" => %{"count" => 2},
             "usable" => false,
             "reason" => "Not settled yet" <> _
           } = result

    assert result["panel_url"] =~ "/__pdt/panel?sid=" <> sid
    assert [%{"bucket" => _, "sql" => _, "count" => 1} | _] = result["groups"]
  end

  test "path and event pick the page and the event" do
    sid = click("one")

    assert {:ok, %{"sid" => ^sid, "event" => "one"}} =
             Tools.call(
               "page_interaction",
               %{"path" => "/demo/interaction", "event" => "one"},
               @opts
             )
  end

  test "an unknown event names the captured ones" do
    sid = click("one")

    assert call_error(%{"sid" => sid, "event" => "nope"}) ==
             ~s(No "nope" event on this page. Captured events: "one".)
  end

  test "a capture without events says so" do
    {_conn, sid} = load_page("/demo/interaction")

    assert call_error(%{"sid" => sid}) =~ "a curl or dead render capture has none"
  end

  test "bad arguments" do
    sid = click("one")

    for bad <- [49, 10_001, "500", 1.5] do
      assert call_error(%{"sid" => sid, "quiet_ms" => bad}) =~ "quiet_ms: an integer from 50 to"
    end

    assert call_error(%{"sid" => sid, "event" => 1}) =~ "event: a string"
    assert call_error(%{"sid" => "unknown"}) =~ "No page captured"
  end
end
