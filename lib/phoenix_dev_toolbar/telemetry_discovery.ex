defmodule PhoenixDevToolbar.TelemetryDiscovery do
  @moduledoc false
  # Event discovery for the Telemetry tab (ADR 18): which :telemetry events a
  # page's LiveView, and the processes it spawns, emit. An OTP 27 trace session
  # (the `:trace` module, never the global tracer) traces calls to
  # `:telemetry.execute/3` (local calls too, so `:telemetry.span/3` is seen)
  # with the `arity` flag and a match spec that returns the event name only:
  # measurements and metadata are never copied to this process.
  #
  # One discovery on the node at a time; it stops by itself after @ttl_ms,
  # @max_calls calls or @max_names names, when the traced process exits, when
  # the panel that asked goes away, or on stop/1. Every stop destroys the
  # session, and so does this process's own exit. Called only from the panel.

  use GenServer

  # OTP 26 has no :trace module: these only run when available?/0.
  @dialyzer {:nowarn_function, do_start: 3, destroy_session: 2, trace_process: 3}

  @name PhoenixDevToolbar.TelemetryDiscovery
  # Read on every Telemetry tab render: OTP 26 would ask the code server each time.
  @available {PhoenixDevToolbar.TelemetryDiscovery, :available?}
  @ttl_ms 30_000
  @max_names 500
  @max_calls 50_000
  @call_timeout 1000
  # The event name, as the trace message's extra term: the arguments stay out.
  @match_spec [{[:"$1", :_, :_], [], [{:message, :"$1"}]}]

  @type status :: %{
          names: [{:telemetry.event_name(), pos_integer()}],
          running?: boolean(),
          stopped: nil | :limit | :time | :exited | :stopped,
          left_ms: non_neg_integer()
        }

  @doc "Whether trace sessions exist on this OTP (27+)."
  @spec available?() :: boolean()
  def available? do
    case :persistent_term.get(@available, nil) do
      nil ->
        available? = Code.ensure_loaded?(:trace)
        :persistent_term.put(@available, available?)
        available?

      available? ->
        available?
    end
  end

  @doc "How long a discovery runs at most, in milliseconds."
  @spec ttl_ms() :: pos_integer()
  def ttl_ms, do: @ttl_ms

  @spec start_link(term()) :: GenServer.on_start()
  def start_link(_arg), do: GenServer.start_link(@name, :ok, name: @name)

  @doc "Starts discovering the events `pid` emits, for `owner` (the panel)."
  @spec start(pid(), pid()) :: :ok | {:error, :busy | :dead | :unavailable}
  def start(pid, owner) when is_pid(pid) and is_pid(owner), do: call({:start, pid, owner})

  @doc "Stops `owner`'s discovery, keeping the names found."
  @spec stop(pid()) :: :ok
  def stop(owner) do
    _ = call({:stop, owner})
    :ok
  end

  @doc "`owner`'s discovery: the names found, most frequent first."
  @spec status(pid()) :: status() | nil
  def status(owner) do
    case call({:status, owner}) do
      {:error, :unavailable} -> nil
      status -> status
    end
  end

  defp call(message) do
    GenServer.call(@name, message, @call_timeout)
  catch
    :exit, _reason -> {:error, :unavailable}
  end

  ## Server

  @impl GenServer
  def init(:ok) do
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)
    {:ok, %{run: nil}}
  end

  @impl GenServer
  def handle_call({:start, pid, owner}, _from, %{run: run} = state) do
    case {available?(), run} do
      {false, _run} ->
        {:reply, {:error, :unavailable}, state}

      {true, %{owner: other, running?: true}} when other != owner ->
        {:reply, {:error, :busy}, state}

      {true, _none_or_mine} ->
        do_start(clear(state), pid, owner)
    end
  end

  def handle_call({:stop, owner}, _from, %{run: %{owner: owner}} = state),
    do: {:reply, :ok, finish(state, :stopped)}

  def handle_call({:stop, _owner}, _from, state), do: {:reply, :ok, state}

  def handle_call({:status, owner}, _from, %{run: %{owner: owner} = run} = state),
    do: {:reply, public(run), state}

  def handle_call({:status, _owner}, _from, state), do: {:reply, nil, state}

  defp do_start(state, pid, owner) do
    session = trace_mod().session_create(:phoenix_dev_toolbar_discovery, self(), [])
    _ = trace_mod().function(session, {:telemetry, :execute, 3}, @match_spec, [:local])

    case trace_process(session, pid, [:call, :arity, :set_on_spawn]) do
      1 ->
        run = %{
          owner: owner,
          session: session,
          started: System.monotonic_time(:millisecond),
          names: %{},
          calls: 0,
          running?: true,
          stopped: nil,
          refs: [Process.monitor(pid), Process.monitor(owner)],
          timer: Process.send_after(self(), {:pdt_discovery_time, session}, @ttl_ms)
        }

        {:reply, :ok, %{state | run: run}}

      _none ->
        trace_mod().session_destroy(session)
        {:reply, {:error, :dead}, state}
    end
  end

  # A pid that died since the caller looked raises badarg: the session made
  # for it is destroyed by the caller, as when no process matched.
  defp trace_process(session, pid, flags) do
    trace_mod().process(session, pid, true, flags)
  rescue
    ArgumentError -> 0
  end

  @impl GenServer
  def handle_info(
        {:trace, _pid, :call, {:telemetry, :execute, 3}, [_ | _] = name},
        %{run: %{running?: true}} = state
      ),
      do: {:noreply, record(state, name)}

  def handle_info({:trace, _pid, :call, _mfa, _extra}, state), do: {:noreply, state}

  def handle_info(
        {:pdt_discovery_time, session},
        %{run: %{session: session, running?: true}} = state
      ),
      do: {:noreply, finish(state, :time)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{run: %{refs: [ref, _owner]}} = state),
    do: {:noreply, finish(state, :exited)}

  def handle_info({:DOWN, ref, :process, _pid, _reason}, %{run: %{refs: [_target, ref]}} = state),
    do: {:noreply, clear(state)}

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = clear(state)
    :ok
  end

  # Names are the atoms the emitter already has: nothing is created here.
  # :telemetry does not check names: a list holding anything else is
  # counted as a call but never listed (the tab prints names as atoms).
  defp record(%{run: run} = state, name) do
    case Enum.all?(name, &is_atom/1) do
      true -> count(state, name)
      false -> limit(state, run.names, run.calls + 1)
    end
  end

  defp count(%{run: run} = state, name) do
    names =
      case run.names do
        %{^name => count} -> %{run.names | name => count + 1}
        names when map_size(names) < @max_names -> Map.put(names, name, 1)
        names -> names
      end

    limit(state, names, run.calls + 1)
  end

  defp limit(%{run: run} = state, names, calls) do
    state = %{state | run: %{run | names: names, calls: calls}}

    case calls >= @max_calls or map_size(names) >= @max_names do
      true -> finish(state, :limit)
      false -> state
    end
  end

  defp finish(%{run: %{running?: true} = run} = state, why) do
    destroy(run)
    drain()
    %{state | run: %{run | running?: false, stopped: why}}
  end

  defp finish(state, _why), do: state

  defp clear(%{run: nil} = state), do: state

  defp clear(%{run: %{refs: [_target, owner_ref]} = run} = state) do
    destroy(run)
    Process.demonitor(owner_ref, [:flush])
    drain()
    %{state | run: nil}
  end

  defp drain do
    receive do
      {:trace, _pid, :call, _mfa, _extra} -> drain()
    after
      0 -> :ok
    end
  end

  defp destroy(%{session: session, refs: [target_ref, _owner], timer: timer, running?: running?}) do
    _ = Process.cancel_timer(timer)
    Process.demonitor(target_ref, [:flush])
    destroy_session(session, running?)
  end

  defp destroy_session(session, true), do: trace_mod().session_destroy(session)
  defp destroy_session(_session, false), do: true

  defp public(run) do
    %{
      names: run.names |> Enum.sort_by(fn {name, count} -> {-count, name} end),
      running?: run.running?,
      stopped: run.stopped,
      left_ms: max(@ttl_ms - (System.monotonic_time(:millisecond) - run.started), 0)
    }
  end

  # Through a variable: OTP 26 has no :trace module, and must compile cleanly.
  defp trace_mod, do: :trace
end
