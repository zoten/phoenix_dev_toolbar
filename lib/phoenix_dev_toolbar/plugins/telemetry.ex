defmodule PhoenixDevToolbar.Plugins.Telemetry do
  @moduledoc """
  Records any `:telemetry` event or span a page triggers ([ADR 18](https://github.com/zoten/phoenix_dev_toolbar/blob/main/adr/18-telemetry-plugin.md)):
  the host's own spans, HTTP clients, mailers, job inserts. Opt-in, not part
  of `:defaults`:

      config :phoenix_dev_toolbar,
        plugins: [
          :defaults,
          {PhoenixDevToolbar.Plugins.Telemetry,
           prefixes: [[:my_app]], metrics: MyAppWeb.Telemetry, events: [[:finch, :request, :stop]]}
        ]

  An event is recorded when it fires in a page's process, or in a process it
  started with `Task` (`$callers`). Work handed to another process (a call into
  a GenServer, a job running later) is not attributed to the page.

  `:telemetry` has no wildcard attach: `prefixes:` match the names the toolbar
  can find, from the `metrics:` module and from the handlers already attached.
  Names are resolved when the toolbar starts, again on the first page request
  (the host application has started by then) and on the tab's Rescan button.
  A name no handler or metric mentions is only attached when listed in
  `events:`.

  On OTP 27 and later, the tab's "Discover events" traces the page's LiveView
  (and the processes it starts) for up to 30 seconds and lists the event names
  it emits. Attach adds a name until the server restarts (Detach removes it);
  attached names count against `max_events:`, and the tab prints the
  `events:` entries to add to keep them.

  ## Options

    * `:events`: exact event names, e.g. `[[:my_app, :checkout, :stop]]`. A name
      ending in `:start`, `:stop` or `:exception` is a span edge, attached as the
      span's `:stop` and `:exception` (a plain event named `...:start` is not
      recorded: a warning says so)
    * `:prefixes`: name prefixes matched against the names found, e.g. `[[:my_app]]`
    * `:metrics`: a module with `metrics/0` (a `Telemetry.Metrics` list): its event names are candidates
    * `:attached`: also take the names other handlers are attached to (default `true`)
    * `:exclude`: names or prefixes never attached
    * `:metadata`: per prefix allowlist of metadata keys, e.g. `[{[:my_app], [:user_id, :plan]}]`
      (the longest matching prefix wins); without one, up to 12 keys are kept, minus heavy
      ones such as `:conn` and `:socket`
    * `:max_events`: the most names attached, a span counting once (default 200; `nil` means the default)

  A span (`:start`, `:stop`, `:exception`) is attached on its `:stop` and
  `:exception` only, and recorded once with its duration. Events the other
  plugins already collect (queries, LiveView callbacks, requests) stay in
  their own tabs. Every value is truncated and redacted (see
  `PhoenixDevToolbar.Truncate`).
  """

  use PhoenixDevToolbar.Plugin, id: :telemetry, name: "Telemetry"

  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Context
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.Panels
  alias PhoenixDevToolbar.Plugins.Telemetry
  alias PhoenixDevToolbar.TelemetryNames
  alias PhoenixDevToolbar.Truncate

  require Logger

  @options [:events, :prefixes, :metrics, :attached, :exclude, :metadata, :max_events]
  @metadata_keys 12
  @measurement_keys 8
  @value_bytes 256
  # Heavy or already shown elsewhere: never copied out of the host's process.
  @drop_keys [:conn, :socket, :telemetry_span_context, :repo, :query, :params, :stacktrace]
  @error_keys [:kind, :reason, :stacktrace]
  # Entries walked past the ones kept, to skip the dropped keys.
  @walk_slack 8
  @refreshed {Telemetry, :refreshed}
  @pins {Telemetry, :pins}
  @max_pins 200

  @impl PhoenixDevToolbar.Plugin
  def init(opts) do
    with :ok <- known(opts),
         :ok <- names(opts, :events, &event_name?/1),
         :ok <- names(opts, :prefixes, &event_name?/1),
         :ok <- names(opts, :exclude, &event_name?/1),
         :ok <- metrics(opts[:metrics]),
         :ok <- boolean(opts, :attached),
         :ok <- allowlist(opts[:metadata]),
         :ok <- max_events(opts[:max_events]) do
      warn_start_events(Keyword.get(opts, :events, []))
      opts = Keyword.update(opts, :events, pins(), &(&1 ++ pins()))
      {names, dropped} = TelemetryNames.resolve(opts, sources(opts))
      warn_dropped(dropped)
      {:ok, %{events: names, metadata: opts[:metadata] || []}}
    end
  end

  @impl PhoenixDevToolbar.Plugin
  def telemetry_events(%{events: events}), do: events

  @impl PhoenixDevToolbar.Plugin
  def panel, do: Panels.Telemetry

  @impl PhoenixDevToolbar.Plugin
  def summary_init(_config), do: %{events: 0, exceptions: 0}

  @impl PhoenixDevToolbar.Plugin
  def summary_add(summary, %Event{kind: :exception}),
    do: %{summary | events: summary.events + 1, exceptions: summary.exceptions + 1}

  def summary_add(summary, %Event{}), do: %{summary | events: summary.events + 1}

  @impl PhoenixDevToolbar.Plugin
  def badges(%{events: 0}), do: []

  def badges(%{events: events, exceptions: 0}),
    do: [%{id: "telemetry", text: "#{events} telemetry", level: :info}]

  def badges(%{events: events, exceptions: exceptions}),
    do: [
      %{id: "telemetry", text: "#{events} telemetry", level: :info},
      %{id: "telemetry-errors", text: span_errors(exceptions), level: :error}
    ]

  defp span_errors(1), do: "1 span error"
  defp span_errors(count), do: "#{count} span errors"

  @doc false
  # Once per boot, from the plug on the first tracked request: the host has
  # started by then, so the handlers it attached in its own `start/2` can be
  # found. One `:persistent_term.get/2` afterwards. The refresh runs in a bare
  # process (no `$callers`), never in the request.
  @spec after_boot() :: :ok
  def after_boot do
    case :persistent_term.get(@refreshed, false) do
      true -> :ok
      false -> first_refresh()
    end
  end

  defp first_refresh do
    :persistent_term.put(@refreshed, true)

    case List.keymember?(Collector.plugins(), Telemetry, 0) do
      true ->
        _pid = spawn(fn -> Collector.refresh(Telemetry) end)
        :ok

      false ->
        :ok
    end
  end

  @doc false
  @spec reset_after_boot() :: :ok
  def reset_after_boot do
    _ = :persistent_term.erase(@refreshed)
    :ok
  end

  @doc false
  # Test support: marks the post-boot refresh as done so a request does not
  # spawn one (`Collector.attach/1` resets the flag).
  @spec mark_refreshed() :: :ok
  def mark_refreshed, do: :persistent_term.put(@refreshed, true)

  @doc false
  # Names pinned from the tab's discovery (ADR 18): attached until the node
  # restarts or unpin/1, on top of the configured ones, after `Collector.refresh/1`.
  # Event names the emitter already created (atoms exist), at most @max_pins.
  @spec pin([:telemetry.event_name()]) :: :ok
  def pin(names) do
    pinned = Enum.take(Enum.uniq(pins() ++ names), @max_pins)
    :persistent_term.put(@pins, pinned)
  end

  @doc false
  # Drops pins; a name also in the configuration stays attached after the refresh.
  @spec unpin([:telemetry.event_name()]) :: :ok
  def unpin(names) do
    :persistent_term.put(@pins, pins() -- names)
  end

  @doc false
  @spec pins() :: [:telemetry.event_name()]
  def pins, do: :persistent_term.get(@pins, [])

  @doc false
  @spec reset_pins() :: :ok
  def reset_pins do
    _ = :persistent_term.erase(@pins)
    :ok
  end

  @impl PhoenixDevToolbar.Plugin
  def collect(event, {measurements, metadata}, %Context{config: config}) do
    kind = kind(event)

    data = %{
      name: event,
      pid: inspect(self()),
      measurements: measurements(measurements),
      metadata: metadata(event, kind, metadata, config.metadata, Truncate.lowered_redact_keys())
    }

    {:record,
     Event.new(:telemetry, kind, put_error(data, kind, metadata),
       duration: duration(kind, measurements)
     )}
  end

  defp kind(event) do
    case List.last(event) do
      :stop -> :span
      :exception -> :exception
      _other -> :point
    end
  end

  defp duration(kind, %{duration: duration})
       when kind in [:span, :exception] and is_integer(duration),
       do: duration

  defp duration(_kind, _measurements), do: nil

  # Event.duration has the duration; time stamps are noise in a row.
  @skip_measurements [:duration, :monotonic_time, :system_time]

  defp measurements(measurements) when is_map(measurements) do
    measurements
    |> first(@measurement_keys, &measurement?/1)
    |> Map.new()
  end

  defp measurements(_other), do: %{}

  defp measurement?({key, value}),
    do: is_atom(key) and is_number(value) and key not in @skip_measurements

  defp metadata(event, kind, metadata, allowlists, redact) when is_map(metadata) do
    metadata
    |> select(event, kind, allowlists)
    |> Map.new(fn {key, value} -> {key(key), value(key, value, redact)} end)
  end

  defp metadata(_event, _kind, _metadata, _allowlists, _redact), do: %{}

  # Walks at most @metadata_keys entries plus the dropped ones it meets: the
  # host's metadata map is never copied whole.
  defp select(metadata, event, kind, allowlists) do
    case allowlist(event, allowlists) do
      nil ->
        drop = drop_keys(kind)
        first(metadata, @metadata_keys, fn {key, _value} -> key not in drop end)

      keys ->
        for key <- Enum.take(keys, @metadata_keys),
            {:ok, value} <- [Map.fetch(metadata, key)],
            do: {key, value}
    end
  end

  # The longest matching prefix wins.
  defp allowlist(event, allowlists) do
    allowlists
    |> Enum.filter(fn {prefix, _keys} -> List.starts_with?(event, prefix) end)
    |> Enum.max_by(fn {prefix, _keys} -> length(prefix) end, fn -> {nil, nil} end)
    |> elem(1)
  end

  # Up to `n` entries passing `keep?`, walking at most `n + @walk_slack` entries.
  defp first(map, n, keep?), do: map |> :maps.iterator() |> first(n, n + @walk_slack, keep?, [])

  defp first(_iterator, 0, _walk, _keep?, acc), do: acc
  defp first(_iterator, _n, 0, _keep?, acc), do: acc

  defp first(iterator, n, walk, keep?, acc) do
    case :maps.next(iterator) do
      :none ->
        acc

      {key, value, next} ->
        case keep?.({key, value}) do
          true -> first(next, n - 1, walk - 1, keep?, [{key, value} | acc])
          false -> first(next, n, walk - 1, keep?, acc)
        end
    end
  end

  # On an exception, kind, reason and stacktrace are shown as the error.
  defp drop_keys(:exception), do: @error_keys ++ @drop_keys
  defp drop_keys(_kind), do: @drop_keys

  defp value(key, value, redact) do
    case Truncate.sensitive_key?(key, redact) do
      true -> ~s("[REDACTED]")
      false -> Truncate.preview(value, @value_bytes, redact)
    end
  end

  defp key(key) when is_atom(key), do: key
  defp key(key), do: key |> Truncate.inspect_value() |> Truncate.string(64)

  defp put_error(data, :exception, %{kind: kind, reason: reason} = metadata)
       when kind in [:error, :exit, :throw] do
    data
    |> Map.put(:error, Truncate.banner(kind, reason))
    |> Map.put(:stacktrace, stacktrace(metadata))
  end

  defp put_error(data, _kind, _metadata), do: data

  defp stacktrace(%{stacktrace: frames}) when is_list(frames), do: Truncate.stacktrace(frames)
  defp stacktrace(_metadata), do: []

  # Attach time only: the metrics module is host code, called once.
  defp sources(opts) do
    metric_names(opts[:metrics]) ++ attached_names(Keyword.get(opts, :attached, true))
  end

  defp metric_names(nil), do: []

  defp metric_names(module) do
    case TelemetryNames.metric_names(module) do
      {:ok, names} ->
        names

      {:error, reason} ->
        Logger.warning("[phoenix_dev_toolbar] Telemetry plugin: #{reason}")
        []
    end
  end

  defp attached_names(true), do: TelemetryNames.attached_names()
  defp attached_names(false), do: []

  defp warn_start_events(events) do
    case Enum.filter(events, &(List.last(&1) == :start)) do
      [] ->
        :ok

      starts ->
        Logger.warning(
          "[phoenix_dev_toolbar] Telemetry plugin: events: entries ending in :start are attached " <>
            "as spans (:stop and :exception), so a plain event with that name is not recorded: " <>
            Enum.map_join(starts, ", ", &inspect/1)
        )
    end
  end

  defp warn_dropped(0), do: :ok

  defp warn_dropped(dropped) do
    Logger.warning(
      "[phoenix_dev_toolbar] Telemetry plugin: #{dropped} event name(s) over max_events not attached"
    )
  end

  # Validation: init/1 errors are logged by the collector and the plugin is
  # left out; the host always boots.

  defp known(opts) when is_list(opts) do
    case Keyword.keys(opts) -- @options do
      [] -> :ok
      unknown -> {:error, "unknown options #{inspect(unknown)}, expected #{inspect(@options)}"}
    end
  end

  defp names(opts, key, valid?) do
    value = Keyword.get(opts, key, [])

    case is_list(value) and Enum.all?(value, valid?) do
      true ->
        :ok

      false ->
        {:error,
         "#{key} must be a list of event names (lists of atoms), got: #{inspect(value, limit: 5)}"}
    end
  end

  defp metrics(module) when is_atom(module), do: :ok
  defp metrics(other), do: {:error, "metrics must be a module, got: #{inspect(other, limit: 5)}"}

  defp boolean(opts, key) do
    case Keyword.get(opts, key, true) do
      value when is_boolean(value) -> :ok
      other -> {:error, "#{key} must be a boolean, got: #{inspect(other, limit: 5)}"}
    end
  end

  defp allowlist(nil), do: :ok

  defp allowlist(entries) when is_list(entries) do
    case Enum.all?(entries, &allowlist_entry?/1) do
      true -> :ok
      false -> allowlist(:invalid)
    end
  end

  defp allowlist(other),
    do:
      {:error,
       "metadata must be a list of {prefix, [key]} with atom keys, got: #{inspect(other, limit: 5)}"}

  defp allowlist_entry?({prefix, keys}), do: event_name?(prefix) and atoms?(keys)
  defp allowlist_entry?(_other), do: false

  defp max_events(nil), do: :ok
  defp max_events(max) when is_integer(max) and max > 0, do: :ok

  defp max_events(other),
    do: {:error, "max_events must be a positive integer, got: #{inspect(other, limit: 5)}"}

  defp event_name?(name), do: name != [] and atoms?(name)

  defp atoms?(list) when is_list(list), do: Enum.all?(list, &is_atom/1)
  defp atoms?(_other), do: false
end
