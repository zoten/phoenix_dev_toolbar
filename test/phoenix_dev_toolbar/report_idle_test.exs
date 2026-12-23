defmodule PhoenixDevToolbar.Report.IdleTest do
  @moduledoc false
  # The idle check of `Report.interaction/2` (ADR 13).
  use ExUnit.Case, async: true

  alias PhoenixDevToolbar.Report.Idle
  alias PhoenixDevToolbar.Session

  defp live_view(owner),
    do: %Session{kind: :live_view, sid: "idle-test", owner: owner, started_at: 0}

  test "a page without a live LiveView is idle" do
    {pid, ref} = spawn_monitor(fn -> :ok end)
    assert_receive {:DOWN, ^ref, :process, ^pid, _reason}

    assert Idle.idle?([])
    assert Idle.idle?([live_view(pid)])
    assert Idle.idle?([%Session{kind: :request, sid: "r", owner: self(), started_at: 0}])
  end

  test "the caller's own LiveView is never called: not idle" do
    refute Idle.idle?([live_view(self())])
  end

  test "one that does not answer is not idle, and costs the timeout only" do
    pid = spawn_link(fn -> receive do: (:stop -> :ok) end)

    refute Idle.idle?([live_view(pid)], 20)
    send(pid, :stop)
  end
end
