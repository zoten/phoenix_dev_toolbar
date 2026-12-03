defmodule PhoenixDevToolbar.TelemetryDiscoveryTest do
  # Uses the application's TelemetryDiscovery (one discovery on the node).
  use ExUnit.Case, async: false

  import PhoenixDevToolbar.ProcessHelpers, only: [wait_until: 1]

  alias PhoenixDevToolbar.TelemetryDiscovery, as: Discovery

  @moduletag :trace_sessions

  setup do
    owner = self()
    on_exit(fn -> Discovery.stop(owner) end)
  end

  # Emits whatever it is told to, from itself and from a task it starts.
  defp emitter do
    spawn(fn -> loop() end)
  end

  defp loop do
    receive do
      {:emit, name, from} ->
        :telemetry.execute(name, %{secret: 1}, %{password: "hunter2"})
        send(from, {:emitted, name})
        loop()

      {:span, name, from} ->
        :telemetry.span(name, %{}, fn -> {:ok, %{}} end)
        send(from, {:emitted, name})
        loop()

      {:many, names, from} ->
        Enum.each(names, &:telemetry.execute(&1, %{}, %{}))
        send(from, {:emitted, names})
        loop()

      {:task, name, from} ->
        Task.async(fn -> :telemetry.execute(name, %{}, %{}) end) |> Task.await()
        send(from, {:emitted, name})
        loop()
    end
  end

  defp emit(pid, kind, name) do
    send(pid, {kind, name, self()})
    assert_receive {:emitted, ^name}
    _ = :sys.get_state(Discovery)
  end

  defp session, do: :sys.get_state(Discovery).run.session
  # session_info(:all) lists weak ids, the second element of a session.
  # Through a variable: OTP 26 has no :trace module and must compile cleanly.
  defp trace_mod, do: :trace

  defp live?({_ref, id}), do: id in trace_mod().session_info(:all)

  test "finds the names a process and its tasks emit, with counts, names only" do
    pid = emitter()
    assert :ok = Discovery.start(pid, self())

    emit(pid, :emit, [:pdt_disc, :a])
    emit(pid, :emit, [:pdt_disc, :a])
    emit(pid, :span, [:pdt_disc, :work])
    emit(pid, :task, [:pdt_disc, :from_task])

    # Trace messages come from other senders than the emitter's reply: poll.
    wait_until(fn -> {[:pdt_disc, :from_task], 1} in Discovery.status(self()).names end)
    assert %{running?: true, names: names} = Discovery.status(self())
    assert {[:pdt_disc, :a], 2} in names
    assert {[:pdt_disc, :work, :start], 1} in names
    assert {[:pdt_disc, :work, :stop], 1} in names
    assert {[:pdt_disc, :from_task], 1} in names
    assert [{[:pdt_disc, :a], 2} | _] = names
  end

  test "stop keeps the names and destroys the session" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    session = session()
    emit(pid, :emit, [:pdt_disc, :a])
    wait_until(fn -> Discovery.status(self()).names != [] end)

    :ok = Discovery.stop(self())

    assert %{running?: false, stopped: :stopped, names: [{[:pdt_disc, :a], 1}]} =
             Discovery.status(self())

    refute live?(session)
    emit(pid, :emit, [:pdt_disc, :b])
    assert %{names: [{[:pdt_disc, :a], 1}]} = Discovery.status(self())
  end

  test "one discovery at a time, a dead process is refused" do
    pid = emitter()
    :ok = Discovery.start(pid, self())

    other = spawn(fn -> receive(do: (:stop -> :ok)) end)
    on_exit(fn -> send(other, :stop) end)
    assert {:error, :busy} = GenServer.call(Discovery, {:start, pid, other})

    :ok = Discovery.stop(self())
    dead = spawn(fn -> :ok end)
    ref = Process.monitor(dead)
    assert_receive {:DOWN, ^ref, :process, ^dead, _reason}
    sessions = trace_mod().session_info(:all)
    assert {:error, :dead} = Discovery.start(dead, self())
    assert trace_mod().session_info(:all) -- sessions == []
  end

  test "a second start by the same owner replaces its run and session" do
    first = session_for(emitter())
    second = session_for(emitter())

    refute live?(first)
    assert live?(second)
  end

  defp session_for(pid) do
    :ok = Discovery.start(pid, self())
    session()
  end

  test "names that are not lists of atoms are never listed" do
    pid = emitter()
    :ok = Discovery.start(pid, self())

    emit(pid, :emit, [:pdt_disc, "not an atom"])
    emit(pid, :emit, [:pdt_disc, :ok])

    wait_until(fn -> Discovery.status(self()).names != [] end)
    assert %{names: [{[:pdt_disc, :ok], 1}]} = Discovery.status(self())
  end

  test "it stops at the names limit" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    session = session()

    names = for i <- 1..500, do: [:pdt_disc, :"limit_#{i}"]
    send(pid, {:many, names, self()})
    assert_receive {:emitted, ^names}

    wait_until(fn -> match?(%{stopped: :limit}, Discovery.status(self())) end)
    assert length(Discovery.status(self()).names) == 500
    refute live?(session)
  end

  test "the run ends when the traced process exits" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    session = session()
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    wait_until(fn -> match?(%{stopped: :exited}, Discovery.status(self())) end)
    refute live?(session)
  end

  test "the run goes with the panel that started it" do
    test = self()

    owner =
      spawn(fn ->
        send(test, {:started, Discovery.start(emitter(), self())})
        receive(do: (:stop -> :ok))
      end)

    assert_receive {:started, :ok}
    session = session()
    ref = Process.monitor(owner)
    send(owner, :stop)
    assert_receive {:DOWN, ^ref, :process, ^owner, :normal}

    wait_until(fn -> :sys.get_state(Discovery).run == nil end)
    refute live?(session)
  end

  test "the time limit stops it" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    session = session()

    send(Discovery, {:pdt_discovery_time, session})

    assert %{running?: false, stopped: :time} = Discovery.status(self())
    refute live?(session)
  end
end
