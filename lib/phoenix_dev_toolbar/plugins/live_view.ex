defmodule PhoenixDevToolbar.Plugins.LiveView do
  @moduledoc """
  The LiveView tab ([ADR 07](https://github.com/zoten/phoenix_dev_toolbar/blob/main/adr/07-live-view-panel.md)): a profiler of every
  callback and render of the page's LiveViews and LiveComponents, the assigns and
  how they change, an event log (server and browser) and the component tree. Part
  of `:defaults`.

      config :phoenix_dev_toolbar, plugins: [:defaults]

  ## Options

    * `trace_messages:` (default `false`): times every `handle_info` and
      `handle_async` of the pages' LiveViews, which have no telemetry
      ([ADR 19](https://github.com/zoten/phoenix_dev_toolbar/blob/main/adr/19-message-tracing.md)).
      Each records when it ran, how long it took, whether it crashed and the
      message's tag only (an atom, a tuple's first atom, a broadcast's `event`),
      never its content or the assigns. It needs OTP 27+ (a trace session of the
      toolbar's own, never the global tracer): on OTP 26 one line is logged and
      nothing changes. The tab, `PhoenixDevToolbar.Report` and the MCP tools then
      list each message with its queries. A traced LiveView pays a few
      microseconds per message. At most 20 LiveViews are traced, and 50 messages
      a second of each recorded, 100 of one page.

          config :phoenix_dev_toolbar,
            plugins: [:defaults, {PhoenixDevToolbar.Plugins.LiveView, trace_messages: true}]

  Leave it out with `{:exclude, PhoenixDevToolbar.Plugins.LiveView}`. Assigns are
  bounded and redacted (see the `redact:` option of the application config).
  """

  # Built-in LiveView collector (ADR 02): one `:callback` event per LiveView and
  # LiveComponent callback, one `:render` event per render.
  #
  # Runs inside the host's LiveView (or dead render request) process, and only
  # for tracked processes: the collector returns before reaching the plugin for
  # everything else. So every value is bounded (Truncate) and nothing calls
  # another process.
  #
  # LiveView emits a component `render` span only when it renders one component
  # on its own: after a component `handle_event` or a `send_update`
  # (`Diff.write_component`, LiveView 1.2+; 1.1 has none). Components rendered
  # as part of their LiveView's render are timed within that render only.

  use PhoenixDevToolbar.Plugin, id: :live_view, name: "LiveView"

  require Logger

  alias Phoenix.LiveView.Socket
  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Components
  alias PhoenixDevToolbar.Context
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.LiveViewCompat
  alias PhoenixDevToolbar.MessageTracer
  alias PhoenixDevToolbar.Truncate

  @lv [:phoenix, :live_view]
  @lc [:phoenix, :live_component]
  @name_bytes 128
  @params_bytes 2048
  @id_inspect [limit: 5, printable_limit: 128]
  # The tasks in flight when the current `handle_event` started (ADR 02).
  @async_key {PhoenixDevToolbar.Plugins.LiveView, :async_running}

  @impl PhoenixDevToolbar.Plugin
  def init(opts),
    do: {:ok, %{trace_messages: trace_messages(Keyword.get(opts, :trace_messages, false))}}

  defp trace_messages(on?) when is_boolean(on?), do: on?

  defp trace_messages(other) do
    Logger.warning(
      "[phoenix_dev_toolbar] trace_messages must be true or false, got: " <>
        "#{inspect(other, limit: 5, printable_limit: 64)}: message tracing is off"
    )

    false
  end

  @impl PhoenixDevToolbar.Plugin
  def telemetry_events(_config) do
    view =
      for callback <- [:mount, :handle_params, :handle_event],
          stage <- [:stop, :exception],
          do: @lv ++ [callback, stage]

    component =
      for callback <- [:handle_event, :update],
          stage <- [:stop, :exception],
          do: @lc ++ [callback, stage]

    starts = [@lv ++ [:handle_event, :start], @lc ++ [:handle_event, :start]]

    starts ++ view ++ component ++ [@lv ++ [:render, :stop], @lv ++ [:render, :exception]]
  end

  @impl PhoenixDevToolbar.Plugin
  def panel, do: PhoenixDevToolbar.Panels.LiveView

  @impl PhoenixDevToolbar.Plugin
  def summary_init(_config), do: %{callbacks: 0, slowest_us: 0}

  @impl PhoenixDevToolbar.Plugin
  def summary_add(summary, %Event{kind: :callback, duration: duration}),
    do: %{callbacks: summary.callbacks + 1, slowest_us: max(summary.slowest_us, duration || 0)}

  def summary_add(summary, %Event{}), do: summary

  @impl PhoenixDevToolbar.Plugin
  def badges(%{callbacks: 0}), do: []

  def badges(%{callbacks: callbacks, slowest_us: slowest_us}) do
    [
      %{
        id: "live",
        text: "#{callbacks} #{noun(callbacks)} · max #{Components.duration(slowest_us)}",
        level: :info,
        title: "LiveView callbacks and the slowest one"
      }
    ]
  end

  defp noun(1), do: "callback"
  defp noun(_callbacks), do: "callbacks"

  @impl PhoenixDevToolbar.Plugin
  # LiveView callbacks run in the LiveView process itself, tracked through the
  # pdict: a `$callers` child is never the page's LiveView.
  def collect(_event, _payload, %Context{source: :caller}), do: :skip

  # Not an event: the tasks already running are kept until the callback ends,
  # so they are never credited to it.
  def collect([:phoenix, _scope, :handle_event, :start], {_measurements, metadata}, _context),
    do: snapshot(metadata)

  def collect(@lv ++ [:render, stage], {measurements, metadata}, _context),
    do: render(stage, measurements, metadata)

  def collect(@lv ++ [callback, stage], {measurements, metadata}, _context),
    do: callback(callback, stage, nil, measurements, metadata)

  def collect(@lc ++ [callback, stage], {measurements, metadata}, _context),
    do: callback(callback, stage, metadata.component, measurements, metadata)

  ## Callbacks

  defp snapshot(%{socket: %Socket{} = socket}) do
    running = {LiveViewCompat.async_pids(socket), LiveViewCompat.async_overflow?(socket)}
    Process.put(@async_key, running)
    :skip
  end

  defp snapshot(_metadata), do: :skip

  defp callback(callback, stage, component, measurements, %{socket: %Socket{} = socket} = meta) do
    data =
      %{
        callback: callback,
        view: socket.view,
        component: component,
        cid: nil,
        id: nil,
        count: nil,
        connected?: Phoenix.LiveView.connected?(socket),
        nested?: LiveViewCompat.nested?(socket),
        event: name(meta[:event]),
        params: params(callback, meta),
        changes: nil,
        pushed: nil,
        error: nil,
        stacktrace: []
      }
      |> Map.merge(component_data(callback, component, socket, meta))
      |> Map.merge(outcome(stage, callback, socket, meta))
      |> Map.merge(async_data(callback, stage, socket))

    {:record, Event.new(:live_view, :callback, data, duration: measurements[:duration])}
  end

  defp async_data(:handle_event, :stop, socket),
    do: started(Process.delete(@async_key), socket)

  defp async_data(:handle_event, :exception, _socket) do
    _ = Process.delete(@async_key)
    %{}
  end

  # What is in flight after any other callback: a later event must not take
  # those tasks for its own.
  defp async_data(_callback, :stop, socket),
    do: %{async_inflight: LiveViewCompat.async_pids(socket)}

  defp async_data(_callback, _stage, _socket), do: %{}

  # No snapshot (attached mid callback) or a partial one: which tasks are new is
  # unknown, so none is credited. `async_refs` are the refs of `async_pids`, in
  # the same order (ADR 19).
  defp started(nil, _socket),
    do: %{async_running: [], async_pids: [], async_refs: [], async_more: false}

  defp started({running, true}, _socket),
    do: %{async_running: running, async_pids: [], async_refs: [], async_more: true}

  defp started({running, false}, socket) do
    {pids, refs} =
      socket
      |> LiveViewCompat.async_tasks()
      |> Enum.reject(fn {pid, _ref} -> pid in running end)
      |> Enum.unzip()

    %{
      async_running: running,
      async_pids: pids,
      async_refs: refs,
      # Each of them is then due a traced `handle_async` (ADR 13).
      async_traced?: MessageTracer.tracing?(),
      async_more: LiveViewCompat.async_overflow?(socket)
    }
  end

  defp params(callback, %{params: params}) when callback in [:handle_event, :handle_params],
    do: Truncate.preview(params, @params_bytes)

  defp params(_callback, _metadata), do: nil

  defp component_data(_callback, nil, _socket, _metadata), do: %{}

  # `update` metadata carries the parent socket and every component updated in
  # one batch (`update_many/1`): time the batch, name the first.
  defp component_data(:update, _component, _socket, %{assigns_sockets: assigns_sockets}) do
    first_id =
      case assigns_sockets do
        [{%{id: id}, _socket} | _] -> component_id(id)
        _ -> nil
      end

    %{count: length(assigns_sockets), id: first_id}
  end

  defp component_data(_callback, _component, %Socket{assigns: assigns}, _metadata) do
    cid =
      case assigns do
        %{myself: %Phoenix.LiveComponent.CID{cid: cid}} -> cid
        _ -> nil
      end

    %{cid: cid, id: component_id(assigns[:id])}
  end

  # `update` `:stop` metadata carries the sockets before the update (plus the
  # updated ones for `update_many/1` only): timed, not diffed.
  defp outcome(:stop, :update, _socket, _metadata), do: %{}

  defp outcome(:stop, _callback, socket, _metadata) do
    %{
      changes: Truncate.changes(socket.assigns, LiveViewCompat.changed_keys(socket)),
      pushed: pushed(LiveViewCompat.push_event_names(socket))
    }
  end

  defp outcome(:exception, _callback, _socket, %{kind: kind, reason: reason} = metadata),
    do: Map.put(crash(metadata), :error, Truncate.banner(kind, reason))

  defp pushed({:ok, names}), do: names
  defp pushed(:unavailable), do: :unavailable

  ## Renders

  defp render(:stop, measurements, metadata), do: record_render(measurements, metadata, %{})

  defp render(:exception, measurements, %{kind: kind, reason: reason} = metadata),
    do:
      record_render(
        measurements,
        metadata,
        Map.put(crash(metadata), :error, Truncate.banner(kind, reason))
      )

  # Exception path only (rare): the trace cut after the last host frame and the
  # first host frame as `origin` (ADR 07).
  defp crash(metadata) do
    frames = metadata[:stacktrace]

    %{
      stacktrace: Truncate.exception_stacktrace(frames, &Collector.host_module?/1),
      origin: Truncate.exception_origin(frames, &Collector.host_module?/1)
    }
    |> put_stack_args(
      Truncate.exception_stack_args(frames, &Collector.host_module?/1, Collector.stack_args())
    )
  end

  # Opt-in call arguments (ADR 03), beside the frames; absent by default.
  defp put_stack_args(data, nil), do: data
  defp put_stack_args(data, args), do: Map.put(data, :stack_args, args)

  defp record_render(measurements, %{socket: %Socket{} = socket} = metadata, extra) do
    data =
      Map.merge(
        %{
          view: socket.view,
          component: metadata[:component],
          cid: metadata[:cid],
          id: component_id(metadata[:id]),
          force?: metadata[:force?],
          changed?: metadata[:changed?],
          error: nil,
          stacktrace: []
        },
        extra
      )

    {:record, Event.new(:live_view, :render, data, duration: measurements[:duration])}
  end

  defp component_id(nil), do: nil
  defp component_id(id), do: Truncate.inspect_value(id, @id_inspect)

  defp name(nil), do: nil
  defp name(name) when is_binary(name), do: Truncate.string(name, @name_bytes)
  defp name(name), do: Truncate.inspect_value(name, @id_inspect)
end
