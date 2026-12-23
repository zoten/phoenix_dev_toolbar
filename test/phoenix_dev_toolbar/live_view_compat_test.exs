defmodule PhoenixDevToolbar.LiveViewCompatTest do
  # Not async: the "changed shape" warning is logged once per node.
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog
  import PhoenixDevToolbar.ProcessHelpers

  alias Phoenix.LiveView.Socket
  alias PhoenixDevToolbar.LiveViewCompat

  require Phoenix.LiveView

  # Sockets are built through LiveView's public API, so these tests break when
  # the installed LiveView changes the internals LiveViewCompat reads.
  defp socket, do: %Socket{}

  describe "changed_keys/1" do
    test "lists the keys assigned since the last render" do
      socket = socket() |> Phoenix.Component.assign(count: 1, name: "Ada")

      assert socket |> LiveViewCompat.changed_keys() |> Enum.sort() == [:count, :name]
    end

    test "is empty when nothing changed" do
      assert LiveViewCompat.changed_keys(socket()) == []
    end

    test "is :all when change tracking is off" do
      socket = %Socket{assigns: %{__changed__: nil, count: 1}}

      assert LiveViewCompat.changed_keys(socket) == :all
    end
  end

  describe "live_view_label/1" do
    test "reads the view a LiveView process labels itself with" do
      {pid, _label} =
        in_process(fn ->
          Process.put(:"$process_label", {Phoenix.LiveView, DemoWeb.PageLive, "lv:phx-1"})
        end)

      assert LiveViewCompat.live_view_label(pid) == {:ok, DemoWeb.PageLive}
    end

    test "is :error for other or dead processes" do
      assert LiveViewCompat.live_view_label(self()) == :error

      assert LiveViewCompat.live_view_label(dead_process()) == :error
    end
  end

  describe "live_view_root/1" do
    test "reads the root element id from the label's topic" do
      {pid, _label} =
        in_process(fn ->
          Process.put(:"$process_label", {Phoenix.LiveView, DemoWeb.PageLive, "lv:phx-1"})
        end)

      assert LiveViewCompat.live_view_root(pid) == {:ok, DemoWeb.PageLive, "phx-1"}
    end

    test "root is nil for a topic of another shape; :error for other processes" do
      {pid, _label} =
        in_process(fn ->
          Process.put(:"$process_label", {Phoenix.LiveView, DemoWeb.PageLive, "other"})
        end)

      assert LiveViewCompat.live_view_root(pid) == {:ok, DemoWeb.PageLive, nil}
      assert LiveViewCompat.live_view_root(self()) == :error
    end
  end

  describe "push_event_names/1" do
    setup do
      LiveViewCompat.reset_warnings()
      on_exit(&LiveViewCompat.reset_warnings/0)
    end

    test "returns pushed event names in push order, never payloads" do
      socket =
        socket()
        |> Phoenix.LiveView.push_event("highlight", %{id: 1})
        |> Phoenix.LiveView.push_event("scroll-to", %{secret: "x"}, dispatch: :before)

      assert LiveViewCompat.push_event_names(socket) == {:ok, ["highlight", "scroll-to"]}
    end

    test "returns an empty list when nothing was pushed" do
      assert LiveViewCompat.push_event_names(socket()) == {:ok, []}
    end

    test "keeps the last 10 names, in push order" do
      socket =
        Enum.reduce(1..15, socket(), fn n, acc ->
          Phoenix.LiveView.push_event(acc, "event-#{n}", %{})
        end)

      assert LiveViewCompat.push_event_names(socket) ==
               {:ok, for(n <- 6..15, do: "event-#{n}")}
    end

    test "truncates long names" do
      socket = Phoenix.LiveView.push_event(socket(), String.duplicate("e", 500), %{})

      assert {:ok, [name]} = LiveViewCompat.push_event_names(socket)
      assert byte_size(name) <= 140
    end

    test "a changed internal shape degrades to :unavailable and warns once" do
      socket = %Socket{private: %{live_temp: %{push_events: :unexpected}}}

      log =
        capture_log(fn ->
          assert LiveViewCompat.push_event_names(socket) == :unavailable
          assert LiveViewCompat.push_event_names(%Socket{private: %{}}) == :unavailable
        end)

      assert [_one] = Regex.scan(~r/push_event names unavailable/, log)

      assert log =~
               "[phoenix_dev_toolbar] push_event names unavailable: phoenix_live_view " <>
                 "#{Application.spec(:phoenix_live_view, :vsn)} changed socket.private.live_temp"
    end
  end

  describe "async_pids/1" do
    setup do
      LiveViewCompat.reset_warnings()
      on_exit(&LiveViewCompat.reset_warnings/0)
    end

    test "lists the pids of the tasks in flight, from a real start_async" do
      socket = %Socket{transport_pid: self(), private: %{}}
      release = make_ref()

      socket =
        Phoenix.LiveView.start_async(socket, :load, fn ->
          receive do: (^release -> :ok)
        end)

      assert [pid] = LiveViewCompat.async_pids(socket)
      assert is_pid(pid) and Process.alive?(pid)
      Process.unlink(pid)
      Process.exit(pid, :kill)
    end

    test "is empty without any task" do
      assert LiveViewCompat.async_pids(%Socket{private: %{}}) == []
      assert LiveViewCompat.async_pids(%Socket{private: %{live_async: %{}}}) == []
    end

    test "takes at most 20" do
      async = Map.new(1..50, &{&1, {make_ref(), self(), :start}})

      assert length(LiveViewCompat.async_pids(%Socket{private: %{live_async: async}})) == 20
    end

    test "tells when there are more than it lists" do
      more = fn n -> %Socket{private: %{live_async: Map.new(1..n, &{&1, {nil, self(), :a}})}} end

      refute LiveViewCompat.async_overflow?(%Socket{private: %{}})
      refute LiveViewCompat.async_overflow?(more.(20))
      assert LiveViewCompat.async_overflow?(more.(21))
    end

    test "a process that is gone has no task in flight" do
      {pid, ref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

      refute LiveViewCompat.async_in_flight?(pid)
    end

    test "a changed internal shape gives [] and warns once" do
      log =
        capture_log(fn ->
          for async <- [:unexpected, %{load: :unexpected}, %{load: {make_ref(), :no_pid, :a}}] do
            assert LiveViewCompat.async_pids(%Socket{private: %{live_async: async}}) == []
          end
        end)

      assert [_one] = Regex.scan(~r/async tasks unavailable/, log)
      assert log =~ "changed socket.private.live_async"
    end
  end

  describe "component_to_html_error?/1" do
    test "recognises LiveView refusing to turn a live component into HTML" do
      component = %Phoenix.LiveView.Component{id: "c", component: DemoWeb.CounterComponent}
      error = catch_error(Phoenix.HTML.Safe.to_iodata(component))

      assert LiveViewCompat.component_to_html_error?(error)
      refute LiveViewCompat.component_to_html_error?(%ArgumentError{message: "other"})
      refute LiveViewCompat.component_to_html_error?(%RuntimeError{message: "cannot convert"})
    end
  end
end
