defmodule PhoenixDevToolbar.TelemetryDiscoveryTest do
  # Uses the application's TelemetryDiscovery (one discovery on the node).
  use ExUnit.Case, async: false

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

  test "finds the names a process and its tasks emit, with counts, names only" do
    pid = emitter()
    assert :ok = Discovery.start(pid, self())

    emit(pid, :emit, [:pdt_disc, :a])
    emit(pid, :emit, [:pdt_disc, :a])
    emit(pid, :span, [:pdt_disc, :work])
    emit(pid, :task, [:pdt_disc, :from_task])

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
    session = :sys.get_state(Discovery).run.session
    emit(pid, :emit, [:pdt_disc, :a])

    :ok = Discovery.stop(self())

    assert %{running?: false, stopped: :stopped, names: [{[:pdt_disc, :a], 1}]} =
             Discovery.status(self())

    refute session in :trace.session_info(:all)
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
    assert {:error, :dead} = Discovery.start(dead, self())
  end

  test "the run ends when the traced process exits, and goes with its panel" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    ref = Process.monitor(pid)
    Process.exit(pid, :kill)
    assert_receive {:DOWN, ^ref, :process, ^pid, :killed}

    PhoenixDevToolbar.ProcessHelpers.wait_until(fn ->
      match?(%{stopped: :exited}, Discovery.status(self()))
    end)
  end

  test "the time limit stops it" do
    pid = emitter()
    :ok = Discovery.start(pid, self())
    session = :sys.get_state(Discovery).run.session

    send(Discovery, {:pdt_discovery_time, session})

    assert %{running?: false, stopped: :time} = Discovery.status(self())
  end
end
