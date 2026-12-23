defmodule PhoenixDevToolbar.MessageTracer do
  @moduledoc false
  # Times `handle_info` and `handle_async`, which have no telemetry (ADR 19).
  # Opt-in (`trace_messages: true` of the LiveView plugin), OTP 27+: one trace
  # session of our own (the `:trace` module, never the global tracer) on the
  # pages' LiveViews. A call and its `return_to` make one `:live_view_message`
  # event.
  #
  # The match specs copy a tag of the message and nothing else: the arguments
  # hold the socket, so a trace message with them would cost what the assigns
  # weigh. Never add `return_trace`, or a term that is not an atom, a reference
  # or a binary.
  #
  # Idle, without a session, unless the Collector turns it on. Host processes
  # only cast to it (`watch/2`), and only while a session is up.

  use GenServer

  require Logger

  # OTP 26 has no :trace module: these only run when it is available.
  @dialyzer {:nowarn_function,
             open_session: 1,
             set_patterns: 2,
             trace_process: 2,
             untrace_process: 2,
             destroy_session: 1,
             delivered: 2}

  alias PhoenixDevToolbar.Event
  alias PhoenixDevToolbar.MessageTracer
  alias PhoenixDevToolbar.Notify
  alias PhoenixDevToolbar.Store
  alias PhoenixDevToolbar.Truncate

  @plugin :live_view_message
  @max_pids 20
  @per_second 50
  # The tracer's own mailbox, read every @check_every trace messages.
  @max_queue 10_000
  @check_every 500
  @tag_bytes 128
  @flags [:call, :arity, :return_to, :monotonic_timestamp]
  # Set while a session is up: the only thing a host process reads.
  @active {MessageTracer, :active}
  # Set by a flood, for the life of the VM.
  @flooded {MessageTracer, :flooded}

  ## Private functions of LiveView, checked on 1.1.0 to 1.2.18
  #
  #   Phoenix.LiveView.Channel.view_handle_info(msg, socket)   (defp)
  #   Phoenix.LiveView.Async.handle_async(socket, component, kind, key, ref, result)
  #
  # A LiveView that renames one of them leaves the pattern matching nothing:
  # one log line, no session.

  # An atom, a tuple's first atom, a broadcast's `event` (a binary only: a
  # struct's `event` field can hold any term), else `:other`.
  @info_spec [
    {[:"$1", :_], [{:is_atom, :"$1"}], [{:message, {{:atom, :"$1"}}}]},
    {[:"$1", :_], [{:is_tuple, :"$1"}, {:is_atom, {:element, 1, :"$1"}}],
     [{:message, {{:tuple, {:element, 1, :"$1"}}}}]},
    {[:"$1", :_],
     [{:is_map, :"$1"}, {:is_map_key, :event, :"$1"}, {:is_binary, {:map_get, :event, :"$1"}}],
     [{:message, {{:event, {:map_get, :event, :"$1"}}}}]},
    {[:_, :_], [], [{:message, :other}]}
  ]

  # `$1` component module, `$2` kind, `$3` key, `$4` ref. The key is an atom, a
  # tuple's first atom, or the first atom of a list (`assign_async`).
  @async_head [:_, :"$1", :"$2", :"$3", :"$4", :_]
  @async_guards [{:is_atom, :"$1"}, {:is_atom, :"$2"}, {:is_reference, :"$4"}]
  @async_spec [
    {@async_head, [{:is_atom, :"$3"} | @async_guards],
     [{:message, {{:async, :"$1", :"$2", :"$4", {{:atom, :"$3"}}}}}]},
    {@async_head, @async_guards ++ [{:is_tuple, :"$3"}, {:is_atom, {:element, 1, :"$3"}}],
     [{:message, {{:async, :"$1", :"$2", :"$4", {{:tuple, {:element, 1, :"$3"}}}}}}]},
    {@async_head, @async_guards ++ [{:is_list, :"$3"}, {:is_atom, {:hd, :"$3"}}],
     [{:message, {{:async, :"$1", :"$2", :"$4", {{:atom, {:hd, :"$3"}}}}}}]},
    {@async_head, @async_guards, [{:message, {{:async, :"$1", :"$2", :"$4", :other}}}]},
    {[:_, :_, :_, :_, :_, :_], [], [{:message, :other_async}]}
  ]

  @patterns [
    {{Phoenix.LiveView.Channel, :view_handle_info, 2}, @info_spec},
    {{Phoenix.LiveView.Async, :handle_async, 6}, @async_spec}
  ]

  @type pattern :: {mfa(), :ets.match_spec()}

  @doc "The traced functions and their match specs."
  @spec patterns() :: [pattern()]
  def patterns, do: @patterns

  @doc "The process trace flags."
  @spec flags() :: [atom()]
  def flags, do: @flags

  @doc """
  Options, for tests: `available?:` (whether trace sessions exist) and
  `patterns:` (`patterns/0`).
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts), do: GenServer.start_link(MessageTracer, opts, name: MessageTracer)

  @doc """
  Turns tracing on or off, as the attached plugins ask (the Collector). Off
  destroys the session. Without a running tracer, nothing happens.
  """
  @spec configure(boolean()) :: :ok
  def configure(on?) when is_boolean(on?) do
    GenServer.call(MessageTracer, {:configure, on?})
  catch
    :exit, _reason -> :ok
  end

  @doc """
  Has the LiveView `pid` of the page `sid` traced. Runs in that process: one
  `:persistent_term` read, and a cast only while a session is up.
  """
  @spec watch(pid(), String.t()) :: :ok
  def watch(pid, sid) when is_pid(pid) and is_binary(sid) do
    case :persistent_term.get(@active, false) do
      true -> GenServer.cast(MessageTracer, {:watch, pid, sid})
      false -> :ok
    end
  end

  ## Server

  @impl GenServer
  def init(opts) do
    # terminate/2 runs on a supervisor shutdown: the session is destroyed then.
    # A killed tracer drops its session with its heap.
    Process.flag(:trap_exit, true)
    Process.flag(:message_queue_data, :off_heap)
    # A tracer restarted after a crash is off until the plugins attach again.
    _ = :persistent_term.erase(@active)

    {:ok,
     %{
       available?: Keyword.get_lazy(opts, :available?, fn -> Code.ensure_loaded?(:trace) end),
       patterns: Keyword.get(opts, :patterns, @patterns),
       session: nil,
       # Already logged why there is no session.
       failed?: false,
       pids: %{},
       # The watched pids, newest first.
       newest: [],
       seen: 0
     }}
  end

  @impl GenServer
  def handle_call({:configure, true}, _from, state), do: {:reply, :ok, turn_on(state)}

  def handle_call({:configure, false}, _from, state),
    do: {:reply, :ok, %{close(state) | failed?: false}}

  @impl GenServer
  def handle_cast({:watch, _pid, _sid}, %{session: nil} = state), do: {:noreply, state}

  def handle_cast({:watch, pid, sid}, %{pids: pids} = state) when is_map_key(pids, pid),
    do: {:noreply, put_in(state.pids[pid].sid, sid)}

  def handle_cast({:watch, pid, sid}, state),
    do: {:noreply, state |> make_room() |> add(pid, sid)}

  @impl GenServer
  def handle_info({:trace_ts, pid, :call, _mfa, tag, at}, state),
    do: {:noreply, traced(update(state, pid, &call(&1, tag, at)))}

  # `return_to` is sent too when an exception unwinds past the traced function:
  # it then names `:gen_server`, which catches what a LiveView raises.
  def handle_info({:trace_ts, pid, :return_to, {into, _function, _arity}, at}, state),
    do: {:noreply, traced(update(state, pid, &finish(&1, pid, at, into == :gen_server)))}

  # A killed process returns from nothing. The DOWN may overtake its last trace
  # messages: what is open is closed once they are all here.
  def handle_info({:DOWN, monitor, :process, pid, _reason}, %{pids: pids} = state) do
    case pids do
      %{^pid => %{monitor: ^monitor} = entry} ->
        entry = %{entry | down: {delivered(state.session, pid), System.monotonic_time()}}
        {:noreply, put_in(state.pids[pid], entry)}

      _unwatched ->
        {:noreply, state}
    end
  end

  def handle_info({:trace_delivered, pid, ref}, %{pids: pids} = state) do
    case pids do
      %{^pid => %{down: {^ref, down_at}} = entry} ->
        _ = finish(entry, pid, down_at, true)
        {:noreply, forget(state, pid)}

      _unwatched ->
        {:noreply, state}
    end
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = close(state)
    :ok
  end

  ## Session

  defp turn_on(%{session: nil, failed?: false} = state) do
    case {:persistent_term.get(@flooded, false), state.available?} do
      {true, _available?} ->
        state

      {false, false} ->
        fail(
          state,
          "trace_messages: true needs OTP 27+ trace sessions: handle_info and handle_async " <>
            "stay untimed"
        )

      {false, true} ->
        open_session(state)
    end
  end

  defp turn_on(state), do: state

  defp open_session(state) do
    # A pattern on a module that is not loaded matches nothing.
    Enum.each(state.patterns, fn {{module, _function, _arity}, _spec} ->
      Code.ensure_loaded(module)
    end)

    session = trace_mod().session_create(:phoenix_dev_toolbar_messages, self(), [])

    case set_patterns(session, state.patterns) do
      :ok ->
        :persistent_term.put(@active, true)
        %{state | session: session}

      {:no_match, {module, function, arity}} ->
        destroy_session(session)

        fail(
          state,
          "message tracing is off: #{inspect(module)}.#{function}/#{arity} matches no " <>
            "function (phoenix_live_view #{Application.spec(:phoenix_live_view, :vsn)})"
        )
    end
  catch
    kind, reason ->
      fail(
        state,
        "message tracing is off, the trace session could not be set up: " <>
          Truncate.banner(kind, reason)
      )
  end

  defp set_patterns(session, patterns) do
    Enum.reduce_while(patterns, :ok, fn {mfa, spec}, :ok ->
      case trace_mod().function(session, mfa, spec, [:local]) do
        0 -> {:halt, {:no_match, mfa}}
        _matched -> {:cont, :ok}
      end
    end)
  end

  defp fail(state, why) do
    Logger.warning("[phoenix_dev_toolbar] " <> why)
    %{state | failed?: true}
  end

  defp close(%{session: nil} = state), do: state

  defp close(%{session: session, pids: pids} = state) do
    _ = :persistent_term.erase(@active)
    destroy_session(session)
    Enum.each(pids, fn {_pid, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    drain()
    %{state | session: nil, pids: %{}, newest: [], seen: 0}
  end

  defp drain do
    receive do
      {:trace_ts, _pid, :call, _mfa, _tag, _at} -> drain()
      {:trace_ts, _pid, :return_to, _mfa, _at} -> drain()
    after
      0 -> :ok
    end
  end

  # More trace messages than we can handle: off for good, before the mailbox
  # weighs on the node.
  defp traced(%{seen: seen} = state) when seen < @check_every, do: %{state | seen: seen + 1}

  defp traced(state) do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, waiting} when waiting > @max_queue -> flooded(state)
      _keeping_up -> %{state | seen: 0}
    end
  end

  defp flooded(state) do
    :persistent_term.put(@flooded, true)

    Logger.warning(
      "[phoenix_dev_toolbar] message tracing stopped: more than #{@max_queue} trace " <>
        "messages waiting. It stays off until the server restarts"
    )

    close(state)
  end

  ## Watched processes

  defp make_room(%{newest: newest} = state) when length(newest) < @max_pids, do: state

  defp make_room(%{newest: newest} = state) do
    oldest = List.last(newest)
    %{monitor: monitor} = Map.fetch!(state.pids, oldest)
    Process.demonitor(monitor, [:flush])
    untrace_process(state.session, oldest)
    forget(state, oldest)
  end

  defp add(state, pid, sid) do
    case trace_process(state.session, pid) do
      1 ->
        entry = %{
          sid: sid,
          monitor: Process.monitor(pid),
          open: nil,
          down: nil,
          window: nil,
          in_window: 0,
          skipped: 0
        }

        %{state | pids: Map.put(state.pids, pid, entry), newest: [pid | state.newest]}

      _gone ->
        state
    end
  end

  defp forget(state, pid),
    do: %{state | pids: Map.delete(state.pids, pid), newest: List.delete(state.newest, pid)}

  defp update(%{pids: pids} = state, pid, fun) do
    case pids do
      %{^pid => entry} -> %{state | pids: %{pids | pid => fun.(entry)}}
      _unwatched -> state
    end
  end

  # At most @per_second messages a second are recorded, the others counted.
  defp call(entry, tag, at) do
    case throttle(entry, at) do
      %{in_window: n} = entry when n < @per_second ->
        %{entry | in_window: n + 1, open: {tag, at}}

      entry ->
        %{entry | skipped: entry.skipped + 1, open: nil}
    end
  end

  defp throttle(%{window: window} = entry, at) do
    case window == nil or at - window >= System.convert_time_unit(1, :second, :native) do
      true -> %{entry | window: at, in_window: 0}
      false -> entry
    end
  end

  # No open call: a `return_to` of a message that was not recorded.
  defp finish(%{open: nil} = entry, _pid, _at, _crashed?), do: entry

  defp finish(%{open: {tag, started}} = entry, pid, at, crashed?) do
    ended = max(at, started)

    data =
      tag
      |> describe()
      |> Map.merge(%{pid: pid, crashed?: crashed?, skipped: entry.skipped})

    event =
      Event.new(@plugin, :message, data,
        at: System.convert_time_unit(ended + System.time_offset(), :native, :microsecond),
        duration: ended - started
      )

    _ = notify(Store.insert(entry.sid, event), entry.sid)
    %{entry | open: nil, skipped: 0}
  end

  defp notify(:ok, sid), do: Notify.event(sid)
  defp notify(_dropped, _sid), do: :ok

  defp describe({:async, component, kind, ref, key}) do
    %{
      callback: :handle_async,
      message: label(key),
      component: component,
      async_ref: ref,
      async_kind: kind
    }
  end

  # A shape of `handle_async/6` the spec does not know.
  defp describe(:other_async),
    do: %{
      callback: :handle_async,
      message: "other",
      component: nil,
      async_ref: nil,
      async_kind: nil
    }

  defp describe(tag),
    do: %{
      callback: :handle_info,
      message: label(tag),
      component: nil,
      async_ref: nil,
      async_kind: nil
    }

  # The message as a reader shows it, bounded. The copy lets go of a large
  # binary the part was cut from.
  defp label({:atom, atom}), do: atom |> inspect() |> cut()
  defp label({:tuple, atom}), do: "{" <> cut(inspect(atom)) <> ", ...}"

  defp label({:event, event}),
    do: event |> cut() |> String.replace_invalid() |> inspect() |> :binary.copy()

  defp label(:other), do: "other"

  defp cut(text), do: text |> Truncate.prefix(@tag_bytes) |> :binary.copy()

  # A pid that died since it mounted raises badarg.
  defp trace_process(session, pid) do
    trace_mod().process(session, pid, true, @flags)
  rescue
    ArgumentError -> 0
  end

  defp untrace_process(session, pid) do
    trace_mod().process(session, pid, false, @flags)
  rescue
    ArgumentError -> 0
  end

  defp destroy_session(session), do: trace_mod().session_destroy(session)

  defp delivered(session, pid), do: trace_mod().delivered(session, pid)

  # Through a variable: OTP 26 has no :trace module, and must compile cleanly.
  defp trace_mod, do: :trace
end
