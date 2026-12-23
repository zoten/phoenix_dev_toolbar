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
  # Per page (sid), all its processes: these events skip the Store's budget.
  @per_second_sid 100
  @max_queue 10_000
  # A flood pauses the tracing; the last of @max_floods ends it.
  @pause_ms 30_000
  @max_floods 3
  @check_every 500
  @tag_bytes 128
  @flags [:call, :arity, :return_to, :monotonic_timestamp]
  # Set while a session is up or paused: the only thing a host process reads.
  @active {MessageTracer, :active}
  # Set by the last flood, for the life of the VM.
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
  @type place :: %{view: module(), nested?: boolean()}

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
  def start_link(opts) do
    # Hibernating lets go of a large `event` binary a tag was cut from.
    GenServer.start_link(MessageTracer, opts, name: MessageTracer, hibernate_after: 1_000)
  end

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
  `:persistent_term` read, and a cast only while tracing is on. `place` is its
  module, and whether it is nested in the page's.
  """
  @spec watch(pid(), String.t(), place()) :: :ok
  def watch(pid, sid, place) when is_pid(pid) and is_binary(sid) do
    case tracing?() do
      true -> GenServer.cast(MessageTracer, {:watch, pid, sid, place})
      false -> :ok
    end
  end

  @doc "Whether tracing is on, a pause after a flood included. One `:persistent_term` read."
  @spec tracing?() :: boolean()
  def tracing?, do: :persistent_term.get(@active, false)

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
       seen: 0,
       # sid => {window start, messages recorded in it}
       sids: %{},
       floods: 0,
       # After a flood: {timer, watched {pid, sid, place}, newest first}.
       paused: nil
     }}
  end

  @impl GenServer
  def handle_call({:configure, true}, _from, state), do: {:reply, :ok, turn_on(state)}

  def handle_call({:configure, false}, _from, state),
    do: {:reply, :ok, %{(state |> close() |> unpause()) | failed?: false}}

  @impl GenServer
  # Mounted during a pause: traced once it is over.
  def handle_cast({:watch, pid, sid, place}, %{paused: {timer, watched}} = state) do
    watched = Enum.take([{pid, sid, place} | List.keydelete(watched, pid, 0)], @max_pids)
    {:noreply, %{state | paused: {timer, watched}}}
  end

  def handle_cast({:watch, _pid, _sid, _place}, %{session: nil} = state), do: {:noreply, state}

  def handle_cast({:watch, pid, sid, place}, %{pids: pids} = state) when is_map_key(pids, pid) do
    %{sid: old} = entry = Map.fetch!(pids, pid)
    state = %{state | pids: %{pids | pid => %{entry | sid: sid, place: place}}}
    {:noreply, release_sid(state, old)}
  end

  def handle_cast({:watch, pid, sid, place}, state),
    do: {:noreply, state |> make_room() |> add(pid, sid, place)}

  @impl GenServer
  def handle_info({:trace_ts, pid, :call, _mfa, tag, at}, state),
    do: {:noreply, state |> call(pid, tag, at) |> traced()}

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

  def handle_info({:resume, ref}, %{paused: {{_timer, ref}, watched}} = state) do
    state = open_session(%{state | paused: nil})
    {:noreply, watched |> Enum.reverse() |> Enum.reduce(state, &rewatch/2)}
  end

  def handle_info(_message, state), do: {:noreply, state}

  @impl GenServer
  def terminate(_reason, state) do
    _ = state |> close() |> unpause()
    :ok
  end

  ## Session

  defp turn_on(%{session: nil, failed?: false, paused: nil} = state) do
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

  defp turn_on(%{session: nil} = state), do: state

  # Reloading a LiveView module drops its pattern: attaching again restores it.
  defp turn_on(state) do
    case set_patterns(state.session, state.patterns) do
      :ok -> state
      {:no_match, mfa} -> state |> close() |> no_match(mfa)
    end
  end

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

      {:no_match, mfa} ->
        destroy_session(session)
        no_match(state, mfa)
    end
  catch
    kind, reason ->
      fail(
        state,
        "message tracing is off, the trace session could not be set up: " <>
          Truncate.banner(kind, reason)
      )
  end

  defp no_match(state, {module, function, arity}) do
    fail(
      state,
      "message tracing is off: #{inspect(module)}.#{function}/#{arity} matches no " <>
        "function (phoenix_live_view #{Application.spec(:phoenix_live_view, :vsn)})"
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
    # Still set when a pause ends without a session.
    _ = :persistent_term.erase(@active)
    Logger.warning("[phoenix_dev_toolbar] " <> why)
    %{state | failed?: true}
  end

  defp close(%{session: nil} = state), do: state

  defp close(%{session: session, pids: pids} = state) do
    _ = :persistent_term.erase(@active)
    destroy_session(session)
    Enum.each(pids, fn {_pid, entry} -> Process.demonitor(entry.monitor, [:flush]) end)
    drain()
    %{state | session: nil, pids: %{}, newest: [], seen: 0, sids: %{}}
  end

  defp drain do
    receive do
      {:trace_ts, _pid, :call, _mfa, _tag, _at} -> drain()
      {:trace_ts, _pid, :return_to, _mfa, _at} -> drain()
    after
      0 -> :ok
    end
  end

  # More trace messages than we can handle: the session goes before the mailbox
  # weighs on the node.
  defp traced(%{seen: seen} = state) when seen < @check_every, do: %{state | seen: seen + 1}

  defp traced(state) do
    case Process.info(self(), :message_queue_len) do
      {:message_queue_len, waiting} when waiting > @max_queue -> flooded(state)
      _keeping_up -> %{state | seen: 0}
    end
  end

  defp flooded(%{floods: floods} = state) when floods + 1 >= @max_floods do
    :persistent_term.put(@flooded, true)
    warn_flood("stopped", "It stays off until the server restarts")
    close(state)
  end

  # A burst over many tabs is over soon: the same LiveViews are traced again
  # after the pause.
  defp flooded(state) do
    watched =
      for pid <- state.newest do
        %{sid: sid, place: place} = Map.fetch!(state.pids, pid)
        {pid, sid, place}
      end

    warn_flood("paused", "It resumes in #{div(@pause_ms, 1000)} s")
    state = close(state)
    # Mounts are noted during the pause.
    :persistent_term.put(@active, true)
    ref = make_ref()
    timer = Process.send_after(self(), {:resume, ref}, @pause_ms)
    %{state | floods: state.floods + 1, paused: {{timer, ref}, watched}}
  end

  defp warn_flood(what, next) do
    Logger.warning(
      "[phoenix_dev_toolbar] message tracing #{what}: more than #{@max_queue} trace " <>
        "messages waiting. #{next}"
    )
  end

  defp unpause(%{paused: nil} = state), do: state

  defp unpause(%{paused: {{timer, _ref}, _watched}} = state) do
    _ = Process.cancel_timer(timer)
    _ = :persistent_term.erase(@active)
    %{state | paused: nil}
  end

  defp rewatch(_watched, %{session: nil} = state), do: state
  defp rewatch({pid, sid, place}, state), do: add(state, pid, sid, place)

  ## Watched processes

  defp make_room(%{newest: newest} = state) when length(newest) < @max_pids, do: state

  defp make_room(%{newest: newest} = state) do
    oldest = List.last(newest)
    %{monitor: monitor} = Map.fetch!(state.pids, oldest)
    Process.demonitor(monitor, [:flush])
    untrace_process(state.session, oldest)
    forget(state, oldest)
  end

  defp add(state, pid, sid, place) do
    case trace_process(state.session, pid) do
      1 ->
        entry = %{
          sid: sid,
          place: place,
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

  defp forget(state, pid) do
    {%{sid: sid}, pids} = Map.pop!(state.pids, pid)
    release_sid(%{state | pids: pids, newest: List.delete(state.newest, pid)}, sid)
  end

  # A page's window goes with its last process.
  defp release_sid(state, sid) do
    case Enum.any?(state.pids, fn {_pid, entry} -> entry.sid == sid end) do
      true -> state
      false -> %{state | sids: Map.delete(state.sids, sid)}
    end
  end

  defp update(%{pids: pids} = state, pid, fun) do
    case pids do
      %{^pid => entry} -> %{state | pids: %{pids | pid => fun.(entry)}}
      _unwatched -> state
    end
  end

  # At most @per_second messages a second of a process, and @per_second_sid of
  # its page, are recorded, the others counted.
  defp call(%{pids: pids, sids: sids} = state, pid, tag, at) when is_map_key(pids, pid) do
    entry = Map.fetch!(pids, pid)
    {window, count} = window({entry.window, entry.in_window}, at)
    {sid_window, sid_count} = window(Map.get(sids, entry.sid, {nil, 0}), at)

    case count < @per_second and sid_count < @per_second_sid do
      true ->
        entry = %{entry | window: window, in_window: count + 1, open: {tag, at}}
        sids = Map.put(sids, entry.sid, {sid_window, sid_count + 1})
        %{state | pids: %{pids | pid => entry}, sids: sids}

      false ->
        entry = %{entry | window: window, in_window: count, skipped: entry.skipped + 1, open: nil}
        %{state | pids: %{pids | pid => entry}}
    end
  end

  defp call(state, _pid, _tag, _at), do: state

  defp window({nil, _count}, at), do: {at, 0}

  defp window({start, count}, at) do
    case at - start >= System.convert_time_unit(1, :second, :native) do
      true -> {at, 0}
      false -> {start, count}
    end
  end

  # No open call: a `return_to` of a message that was not recorded.
  defp finish(%{open: nil} = entry, _pid, _at, _crashed?), do: entry

  defp finish(%{open: {tag, started}} = entry, pid, at, crashed?) do
    ended = max(at, started)

    data =
      tag
      |> describe()
      |> Map.merge(entry.place)
      |> Map.merge(%{pid: pid, crashed?: crashed?, skipped: entry.skipped})

    event =
      Event.new(@plugin, :message, data,
        at: System.convert_time_unit(ended + System.time_offset(), :native, :microsecond),
        duration: ended - started
      )

    recorded(Store.insert_unmetered(entry.sid, event), %{entry | open: nil})
  end

  defp recorded(:ok, entry) do
    _ = Notify.event(entry.sid)
    %{entry | skipped: 0}
  end

  defp recorded(_no_session, entry), do: %{entry | skipped: entry.skipped + 1}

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
