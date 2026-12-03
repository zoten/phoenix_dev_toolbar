defmodule PhoenixDevToolbar.TracerTest do
  # Uses the application's Tracer (one trace on the node at a time).
  use ExUnit.Case, async: false

  import PhoenixDevToolbar.ProcessHelpers

  alias PhoenixDevToolbar.Tracer

  @moduletag :trace_sessions

  defp status(owner \\ self()), do: Tracer.status(owner)

  # The Tracer has handled every trace message sent before this call. A DOWN
  # comes from another sender, so the tests that wait on one poll instead.
  defp sync, do: _ = :sys.get_state(Tracer)

  # The trace session of the running trace: private state, read in one place,
  # to deliver the TTL timer now and to check the session died with a crash.
  defp trace_session, do: :sys.get_state(Tracer).trace.session

  setup do
    # on_exit runs in another process: stop this test's trace by its owner.
    owner = self()
    on_exit(fn -> Tracer.stop(owner) end)
  end

  test "records what the process receives and sends, redacted" do
    pid = ponger()
    assert Tracer.start(pid, self()) == :ok

    send(pid, {:ping, self(), %{password: "hunter2", name: "Ada"}})
    assert_receive {:pong, _payload}

    assert %{running?: true, events: [received, sent]} = status()
    assert %{dir: :in, peer: nil, message: message} = received
    assert message =~ "Ada"
    assert message =~ "[REDACTED]"
    refute message =~ "hunter2"
    assert %{dir: :out, peer: me} = sent
    assert me == self()
  end

  test "stops by itself at the message limit" do
    pid = ponger()
    :ok = Tracer.start(pid, self())

    for n <- 1..Tracer.max_events(), do: send(pid, {:ping, self(), n})
    for _ <- 1..Tracer.max_events(), do: assert_receive({:pong, _n})

    assert %{running?: false, stopped: :limit, events: events} = status()
    assert length(events) == Tracer.max_events()

    send(pid, {:ping, self(), :after})
    assert_receive {:pong, :after}
    assert length(status().events) == Tracer.max_events()
  end

  test "stops when the process exits; Stop keeps what it recorded" do
    pid = idle_process()
    :ok = Tracer.start(pid, self())
    send(pid, :hello)
    stop(pid)
    wait_until(fn -> match?(%{stopped: :exited}, status()) end)

    assert %{running?: false, stopped: :exited, events: [%{message: ":hello"} | _rest]} =
             status()

    pinged = ponger()
    :ok = Tracer.start(pinged, self())
    :ok = Tracer.stop(self())
    send(pinged, {:ping, self(), :untraced})
    assert_receive {:pong, :untraced}

    assert %{running?: false, stopped: :stopped, events: []} = status()
  end

  test "one trace on the node: another panel is told it is busy" do
    pid = ponger()
    :ok = Tracer.start(pid, self())
    other = idle_process()

    assert Tracer.start(pid, other) == {:error, :busy}
    assert status(other) == nil
  end

  test "the panel going away clears its trace" do
    pid = ponger()
    owner = idle_process()
    :ok = Tracer.start(pid, owner)

    stop(owner)
    wait_until(fn -> status(owner) == nil end)

    assert Tracer.start(pid, self()) == :ok
  end

  test "a finished trace still goes with its panel" do
    pid = idle_process()
    owner = idle_process()
    :ok = Tracer.start(pid, owner)
    :ok = Tracer.stop(owner)
    assert %{running?: false} = status(owner)

    stop(owner)

    wait_until(fn -> status(owner) == nil end)
  end

  test "an exited process cannot be traced" do
    pid = idle_process()
    stop(pid)

    assert Tracer.start(pid, self()) == {:error, :dead}
  end

  test "a process that died before the start leaves no session behind" do
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _reason}

    sessions = trace_mod().session_info(:all)
    assert {:error, _dead} = Tracer.start(dead, self())
    assert trace_mod().session_info(:all) -- sessions == []
  end

  test "stops by itself when its time is up" do
    pid = ponger()
    :ok = Tracer.start(pid, self())
    session = trace_session()

    # The timer the Tracer armed, delivered now instead of after the TTL.
    send(Tracer, {:pdt_trace_time, session})
    sync()

    assert %{running?: false, stopped: :time} = status()

    send(pid, {:ping, self(), :after})
    assert_receive {:pong, :after}
    assert %{events: []} = status()
  end

  test "a Tracer crash ends the trace; a new one can start" do
    # The crash hits a Tracer of this test's supervisor: the toolbar's
    # supervisor spends no restart intensity, so repeated runs stay green.
    own_copy!(Tracer)

    pid = ponger()
    :ok = Tracer.start(pid, self())
    session = trace_session()
    tracer = Process.whereis(Tracer)
    ref = Process.monitor(tracer)

    Process.exit(tracer, :kill)
    assert_receive {:DOWN, ^ref, :process, ^tracer, :killed}

    # Restarted, with no trace.
    wait_until(fn -> Process.whereis(Tracer) not in [nil, tracer] end)
    assert status() == nil

    # The old session died with its tracer: the target is not traced any more.
    assert trace_mod().info(session, pid, :flags) == {:flags, []}

    :ok = Tracer.start(pid, self())
    send(pid, {:ping, self(), :again})
    assert_receive {:pong, :again}
    assert %{running?: true, events: [%{dir: :in}, %{dir: :out}]} = status()
  end

  # Through a function, as the Tracer does: OTP 26 has no :trace module, and
  # must compile without an undefined-function warning.
  defp trace_mod, do: :trace
end
