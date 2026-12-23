defmodule PhoenixDevToolbar.Collector do
  @moduledoc false
  # Telemetry entry point (ADR 02). One handler per event name fans out to the
  # plugins that declared it. Handlers run inside host processes:
  #
  #   * untracked process: one pdict read (plus `$callers` lookups) and return
  #   * never raise: `:telemetry` detaches a raising handler for good
  #   * a raising plugin is quarantined and logged once, others keep working

  require Logger

  alias PhoenixDevToolbar.Attribution
  alias PhoenixDevToolbar.Collector
  alias PhoenixDevToolbar.Config
  alias PhoenixDevToolbar.Context
  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.MessageTracer
  alias PhoenixDevToolbar.Notify
  alias PhoenixDevToolbar.Plugins
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.Tracker
  alias PhoenixDevToolbar.Truncate

  @mount_start [:phoenix, :live_view, :mount, :start]

  # Callback boundaries (ADR 02): a tracked process starts a new span at each
  # start (before the plugins see it) and each stop or exception (after).
  @span_callbacks [
    [:phoenix, :live_view, :mount],
    [:phoenix, :live_view, :handle_params],
    [:phoenix, :live_view, :handle_event],
    [:phoenix, :live_view, :render],
    [:phoenix, :live_component, :update],
    [:phoenix, :live_component, :handle_event]
  ]
  @span_edges Map.new(
                for [:phoenix, scope, callback] <- @span_callbacks,
                    {stage, edge} <- [start: :before, stop: :after, exception: :after],
                    do: {[:phoenix, scope, callback, stage], edge}
              )

  @plugins_key {Collector, :plugins}
  @configs_key {Collector, :configs}
  @attached_key {Collector, :attached}
  @routes_key {Collector, :routes}
  @host_roots_key {Collector, :host_roots}
  @project_root_key {Collector, :project_root}
  @stack_args_key {Collector, :stack_args}

  @doc """
  The resolved `stack_args:` settings (ADR 03), or nil: off, or not attached
  yet. Read on the exception path only: one `:persistent_term` lookup.
  """
  @spec stack_args() :: Config.stack_args() | nil
  def stack_args, do: :persistent_term.get(@stack_args_key, nil)

  @doc """
  Whether `module` is the host's own code (ADR 07): its source file lies under
  a host source root (`attach/1` resolves them) and not under the deps path.
  Based on `module_info(:compile)[:source]`, so a module created and
  code-reloaded during the session counts, unlike an application's module list.
  False for an unloaded module or when the roots are unknown. Reads the module
  attributes: for the exception path only, never for a regular handler.
  """
  @spec host_module?(term()) :: boolean()
  def host_module?(module) when is_atom(module) do
    case :persistent_term.get(@host_roots_key, nil) do
      {roots, deps} -> host_source?(module_source(module), roots, deps)
      nil -> false
    end
  end

  def host_module?(_other), do: false

  defp module_source(module) do
    case function_exported?(module, :module_info, 1) do
      true -> Keyword.get(module.module_info(:compile), :source)
      false -> nil
    end
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end

  defp host_source?(source, roots, deps) when is_list(source) or is_binary(source) do
    source = source |> to_string() |> Path.expand()
    not under?(source, deps) and Enum.any?(roots, &under?(source, &1))
  end

  defp host_source?(_source, _roots, _deps), do: false

  defp under?(path, root), do: String.starts_with?(path, root <> "/")

  # The checkout the server runs from: the directory of the Mix project's file,
  # so the umbrella's own for an umbrella. `nil` when no Mix project is loaded
  # or the path is not text.
  defp resolve_project_root do
    case Code.ensure_loaded?(Mix.Project) and Mix.Project.get() do
      mix when is_atom(mix) and mix not in [nil, false] -> project_dir()
      _none -> nil
    end
  rescue
    _ -> nil
  catch
    _kind, _reason -> nil
  end

  defp project_dir do
    dir = Mix.Project.project_file() |> Path.dirname() |> Path.expand()

    case String.valid?(dir) do
      true -> dir
      false -> nil
    end
  end

  # The Mix project's directory, or an umbrella's app directories. From an
  # umbrella child's directory only that child counts. `nil` when no Mix
  # project is loaded.
  defp resolve_host_roots do
    case Code.ensure_loaded?(Mix.Project) and Mix.Project.get() do
      mix when is_atom(mix) and mix not in [nil, false] -> mix_roots()
      _none -> nil
    end
  rescue
    _ -> nil
  catch
    _kind, _reason -> nil
  end

  defp mix_roots do
    base = Mix.Project.project_file() |> Path.dirname()

    roots =
      case Mix.Project.config()[:apps_paths] do
        paths when is_map(paths) and map_size(paths) > 0 ->
          for {_app, path} <- paths, do: Path.expand(path, base)

        _none ->
          [Path.expand(base)]
      end

    {roots, Path.expand(Mix.Project.deps_path(), base)}
  end

  @doc """
  The directory of the Mix project the server runs, as found by the last
  `attach/1`: for an umbrella, the umbrella's directory. `nil` without a Mix
  project. MCP answers and the boot log line name it (ADR 15).
  """
  @spec project_root() :: String.t() | nil
  def project_root, do: :persistent_term.get(@project_root_key, nil)

  @doc """
  Attaches handlers for `plugins` (`Config.plugins/0` entries, or bare modules),
  replacing any previous attachment. Runs each plugin's `init/1` here: a plugin
  whose `init/1` or `telemetry_events/1` fails is logged and left out.
  """
  @spec attach([Config.entry() | module()]) :: :ok
  def attach(plugins), do: locked(fn -> do_attach(plugins) end)

  defp do_attach(plugins) do
    do_detach()
    :persistent_term.put(@host_roots_key, resolve_host_roots())
    :persistent_term.put(@project_root_key, resolve_project_root())

    :persistent_term.put(
      @stack_args_key,
      Config.stack_args(Application.get_env(:phoenix_dev_toolbar, :stack_args, false))
    )

    attached = Enum.flat_map(plugins, &attachable/1)
    store_attached(attached)
    routes = handlers(attached)
    :persistent_term.put(@routes_key, routes)
    Enum.each(Map.keys(routes), &attach_event/1)
    trace_messages(attached)
    # Names resolved again on the next page request (ADR 18).
    Plugins.Telemetry.reset_after_boot()
  end

  # The handler config is nil: `:telemetry` copies it into every emitting
  # process, tracked or not. Which plugins an event goes to is read from
  # persistent_term (no copy) once a process is known to be tracked, so a
  # refresh changes it without detaching a handler.
  defp attach_event(event) do
    case :telemetry.attach({Collector, event}, event, &Collector.handle_event/4, nil) do
      :ok -> :ok
      {:error, :already_exists} -> :ok
    end
  end

  # attach/1, refresh/1 and detach/0 run one at a time.
  defp locked(fun), do: :global.trans({{Collector, :attach}, self()}, fun, [node()])

  @doc """
  Runs `plugin`'s `init/1` and `telemetry_events/1` again with the options it
  was attached with, then attaches the events it gained and detaches the ones
  no plugin wants anymore: the other handlers are never touched. For a plugin
  whose names depend on the running system (the Telemetry plugin, ADR 18). A
  quarantined plugin stays quarantined. Serialized with `attach/1` and
  `detach/0`.
  """
  @spec refresh(module()) :: :ok | {:error, :not_attached | :init_failed}
  def refresh(plugin), do: locked(fn -> do_refresh(plugin) end)

  @doc """
  `refresh/1` in a process of its own, waited for at most `timeout` ms
  (`:crashed` when that process dies): a caller that dies (a panel closed
  mid-rescan) never stops it half way.
  """
  @spec refresh_detached(module(), timeout()) ::
          :ok | {:error, :not_attached | :init_failed | :crashed | :timeout}
  def refresh_detached(plugin, timeout) do
    parent = self()
    {pid, ref} = spawn_monitor(fn -> send(parent, {:pdt_refreshed, self(), refresh(plugin)}) end)

    receive do
      {:pdt_refreshed, ^pid, result} ->
        Process.demonitor(ref, [:flush])
        result

      {:DOWN, ^ref, :process, ^pid, _reason} ->
        {:error, :crashed}
    after
      timeout ->
        Process.demonitor(ref, [:flush])
        {:error, :timeout}
    end
  end

  defp do_refresh(plugin) do
    attached = :persistent_term.get(@attached_key, [])

    with {^plugin, _id, _config, _events, opts} <-
           List.keyfind(attached, plugin, 0, :not_attached),
         {:ok, id, config, events} <- start(plugin, opts) do
      attached = List.keyreplace(attached, plugin, 0, {plugin, id, config, events, opts})
      store_attached(attached)
      trace_messages(attached)
      reroute(handlers(attached))
    else
      :not_attached ->
        {:error, :not_attached}

      {:skip, why} ->
        Logger.warning(
          "[phoenix_dev_toolbar] plugin #{inspect(plugin)} keeps its previous events, " <>
            "refreshing failed: #{why}"
        )

        {:error, :init_failed}
    end
  end

  defp reroute(routes) do
    old = :persistent_term.get(@routes_key, %{})
    :persistent_term.put(@routes_key, routes)
    Enum.each(Map.keys(routes) -- Map.keys(old), &attach_event/1)

    for event <- Map.keys(old) -- Map.keys(routes) do
      _ = :telemetry.detach({Collector, event})
    end

    :ok
  end

  defp store_attached(attached) do
    :persistent_term.put(@attached_key, attached)

    :persistent_term.put(
      @plugins_key,
      Enum.map(attached, fn {plugin, _id, config, _events, _opts} -> {plugin, config} end)
    )

    :persistent_term.put(
      @configs_key,
      Map.new(attached, fn {plugin, id, config, _events, _opts} -> {plugin, {id, config}} end)
    )
  end

  # The message tracer follows the attached LiveView plugin (ADR 19). Attaching
  # again keeps its session, so the pages already traced stay traced.
  defp trace_messages(attached) do
    attached
    |> Enum.any?(&match?({Plugins.LiveView, _id, %{trace_messages: true}, _events, _opts}, &1))
    |> MessageTracer.configure()
  end

  defp handlers(attached) do
    attached
    |> Enum.flat_map(fn {plugin, _id, _config, events, _opts} ->
      Enum.map(events, &{&1, plugin})
    end)
    |> Enum.group_by(&elem(&1, 0), &elem(&1, 1))
    |> Map.new(fn {event, event_plugins} -> {event, yield_shared(event_plugins)} end)
    # Session tracking needs the mount event, and spans the callback
    # boundaries, even when no plugin asks for them.
    |> then(fn by_event ->
      Enum.reduce(Map.keys(@span_edges), by_event, &Map.put_new(&2, &1, []))
    end)
  end

  # The Telemetry plugin (ADR 18) records any name it resolves: an event
  # another plugin also collects stays in that plugin's tab only, whatever
  # the configuration order.
  defp yield_shared([_, _ | _] = event_plugins),
    do: List.delete(event_plugins, Plugins.Telemetry)

  defp yield_shared(event_plugins), do: event_plugins

  @doc false
  # Whether a plugin other than `plugin` collects `event` (ADR 18: the tab's
  # discovery marks those names as covered elsewhere).
  @spec collected_by_other?(:telemetry.event_name(), module()) :: boolean()
  def collected_by_other?(event, plugin),
    do: Map.get(:persistent_term.get(@routes_key, %{}), event, []) -- [plugin] != []

  @doc "The attached plugins with their config, in configuration order."
  @spec plugins() :: [{module(), term()}]
  def plugins, do: :persistent_term.get(@plugins_key, [])

  defp attachable(entry) do
    {plugin, opts} = normalize(entry)
    release(plugin)

    case start(plugin, opts) do
      {:ok, id, config, events} ->
        [{plugin, id, config, events, opts}]

      {:skip, why} ->
        Logger.error("[phoenix_dev_toolbar] plugin #{inspect(plugin)} is disabled: #{why}")
        []
    end
  end

  defp normalize({plugin, opts}) when is_atom(plugin) and is_list(opts), do: {plugin, opts}
  defp normalize(plugin) when is_atom(plugin), do: {plugin, []}
  defp normalize(other), do: {other, nil}

  # A bad event name would make :telemetry.attach/4 raise in the host's
  # application start: checked here, the plugin is skipped instead.
  defp start(plugin, opts) when not is_atom(plugin) or not is_list(opts),
    do: skip(plugin, "expected Module or {Module, opts}")

  defp start(plugin, opts) do
    with id when is_atom(id) and id not in [nil, true, false] <- plugin.id(),
         {:ok, config} <- init(plugin, opts),
         events when is_list(events) <- plugin.telemetry_events(config),
         true <- Enum.all?(events, &event_name?/1) do
      {:ok, id, config, Enum.uniq(events)}
    else
      {:error, reason} when is_binary(reason) ->
        skip(plugin, "init/1 returned an error: #{reason}")

      false ->
        skip(plugin, "telemetry_events/1 must return lists of atoms")

      other ->
        skip(plugin, "unexpected return: #{inspect(other, limit: 5)}")
    end
  catch
    kind, reason -> skip(plugin, Exception.format(kind, reason, __STACKTRACE__))
  end

  defp event_name?([_ | _] = name), do: Enum.all?(name, &is_atom/1)
  defp event_name?(_name), do: false

  defp init(plugin, opts) do
    # function_exported?/3 does not load the module: a plugin not loaded yet
    # would silently skip its init/1.
    case Code.ensure_loaded?(plugin) and function_exported?(plugin, :init, 1) do
      true -> plugin.init(opts)
      false -> {:ok, opts}
    end
  end

  defp skip(_plugin, why), do: {:skip, why}

  @doc "Detaches every toolbar handler; a later `refresh/1` finds nothing attached."
  @spec detach() :: :ok
  def detach do
    locked(fn ->
      do_detach()
      MessageTracer.configure(false)
    end)
  end

  defp do_detach do
    for %{id: {Collector, _event} = id} <- :telemetry.list_handlers([]) do
      _ = :telemetry.detach(id)
    end

    _ = :persistent_term.erase(@attached_key)
    _ = :persistent_term.erase(@routes_key)
    :ok
  end

  @doc false
  @spec handle_event(:telemetry.event_name(), map(), map(), nil) :: :ok
  def handle_event(event, measurements, metadata, _config) do
    maybe_track(event, metadata)

    case Attribution.current() do
      nil ->
        :ok

      {sid, :self, span} ->
        edge = Map.get(@span_edges, event)
        context = %Context{sid: sid, source: :self, span: span_before(edge, span)}
        collect(event, {measurements, metadata}, context)
        span_after(edge)

      {sid, :caller, span} ->
        context = %Context{sid: sid, source: :caller, span: span}
        collect(event, {measurements, metadata}, context)
    end
  catch
    # Every class: `:telemetry` detaches a handler on throws and exits too.
    kind, reason ->
      log_failure(Collector, "collector raised", kind, reason, __STACKTRACE__)
  end

  defp span_before(:before, _span), do: Attribution.next_span()
  defp span_before(_edge, span), do: span

  defp span_after(:after) do
    _ = Attribution.next_span()
    :ok
  end

  defp span_after(_edge), do: :ok

  @doc false
  @spec quarantined?(module()) :: boolean()
  def quarantined?(plugin), do: :persistent_term.get(quarantine_key(plugin), nil) != nil

  @doc "Why `plugin` was disabled (a bounded error banner), or nil."
  @spec quarantine_reason(module()) :: String.t() | nil
  def quarantine_reason(plugin), do: :persistent_term.get(quarantine_key(plugin), nil)

  @doc """
  Re-enables a quarantined plugin (the panel's Re-enable button). Erasing a
  persistent_term is expensive: only on an explicit user action.
  """
  @spec release(module()) :: :ok
  def release(plugin) do
    _ = :persistent_term.erase(quarantine_key(plugin))
    :ok
  end

  defp maybe_track(@mount_start, %{socket: socket} = metadata),
    do: Tracker.live_view_mount(socket, metadata[:uri])

  defp maybe_track(_event, _metadata), do: :ok

  defp collect(event, payload, %Context{} = context) do
    plugins = Map.get(:persistent_term.get(@routes_key, %{}), event, [])
    configs = :persistent_term.get(@configs_key, %{})

    for plugin <- plugins,
        not quarantined?(plugin),
        {:ok, {id, config}} <- [Map.fetch(configs, plugin)],
        do: collect_one(plugin, id, event, payload, %{context | config: config})

    :ok
  end

  # Only the plugin's own code can quarantine it: Store and Notify failures are
  # ours and are handled by the handler level catch. Events are stamped with
  # the plugin's own id: a plugin cannot record into another one's tab or cap.
  defp collect_one(plugin, id, event, payload, %Context{sid: sid} = context) do
    case run_plugin(plugin, event, payload, context) do
      {:record, %Event{} = recorded} ->
        maybe_notify(Store.insert(sid, %{recorded | plugin: id, span: context.span}), sid)

      _skip_or_quarantined ->
        :ok
    end
  end

  defp run_plugin(plugin, event, payload, context) do
    case plugin.collect(event, payload, context) do
      {:record, %Event{}} = record ->
        record

      :skip ->
        :skip

      other ->
        raise ArgumentError,
              "expected {:record, %Event{}} or :skip, got: #{inspect(other, limit: 5)}"
    end
  catch
    kind, reason ->
      quarantine(plugin, kind, reason, __STACKTRACE__, context.sid)
      :quarantined
  end

  defp error_type(%{__struct__: module}), do: module
  defp error_type(_reason), do: :other

  defp maybe_notify(:ok, sid), do: Notify.event(sid)
  defp maybe_notify(_result, _sid), do: :ok

  # Stores the bounded banner the panel shows; logs the full error once.
  # `:persistent_term.put/2` is expensive, but runs once per quarantine.
  # The page that triggered it is notified, so its open panel shows the
  # disabled tab right away (Notify is a non blocking Registry dispatch).
  defp quarantine(plugin, kind, reason, stacktrace, sid) do
    key = quarantine_key(plugin)

    case :persistent_term.get(key, nil) do
      nil ->
        :persistent_term.put(key, Truncate.banner(kind, reason))
        Notify.event(sid)

        Logger.error(
          "[phoenix_dev_toolbar] plugin #{inspect(plugin)} (now disabled) raised:\n" <>
            Exception.format(kind, reason, stacktrace)
        )

      _banner ->
        :ok
    end
  end

  defp quarantine_key(plugin), do: {Collector, :quarantined, plugin}

  # `:persistent_term.put/2` is expensive, but runs once per key.
  @doc false
  # Logs a failure of toolbar code running in a host process, once per
  # {scope, kind, exception module or :other} until the key is erased. The
  # message is only built when it is logged, and is bounded: a throw or exit
  # reason and the stacktrace can be huge.
  @spec log_failure(module(), String.t(), :error | :exit | :throw, term(), Exception.stacktrace()) ::
          :ok
  def log_failure(scope, what, kind, reason, stacktrace) do
    key = {scope, :logged, kind, error_type(reason)}

    case :persistent_term.get(key, false) do
      true ->
        :ok

      false ->
        :persistent_term.put(key, true)

        Logger.error(
          "[phoenix_dev_toolbar] #{what}:\n" <>
            Truncate.banner(kind, reason) <>
            "\n" <> Exception.format_stacktrace(Enum.take(stacktrace, 10))
        )
    end
  end
end
