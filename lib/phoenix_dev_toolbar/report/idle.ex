defmodule PhoenixDevToolbar.Report.Idle do
  @moduledoc false
  # Whether the LiveViews of a page have nothing left in flight, asked at read
  # time by `Report.interaction/2` (ADR 13). The calls into the host's LiveViews
  # are made by one process of their own, killed at the timeout: a busy LiveView
  # costs the reader the budget, nothing more. Only a verdict comes back.

  alias PhoenixDevToolbar.LiveViewCompat
  alias PhoenixDevToolbar.Session
  alias PhoenixDevToolbar.Store

  @timeout_ms 1_000

  @doc """
  True when no LiveView process of `sessions` has an async task in flight: all
  answered within `timeout` ms, shared by all of them. A process that is gone is
  idle. False for the caller's own LiveView, which cannot answer while it reads.
  Never raises.
  """
  @spec idle?([Session.t()], pos_integer()) :: boolean()
  def idle?(sessions, timeout \\ @timeout_ms) do
    case live_views(sessions) do
      [] -> true
      pids -> self() not in pids and ask(pids, timeout)
    end
  end

  # The owner of each LiveView session, plus its nested LiveViews.
  defp live_views(sessions) do
    for %Session{kind: :live_view, sid: sid, owner: owner} <- sessions,
        pid <- [owner | tracked(sid)],
        is_pid(pid) and node(pid) == node() and Process.alive?(pid),
        uniq: true,
        do: pid
  end

  defp tracked(sid) do
    Store.pids_for(sid)
  rescue
    ArgumentError -> []
  end

  # Not linked: nothing that happens to the asking process reaches the caller.
  defp ask(pids, timeout) do
    parent = self()
    ref = make_ref()

    {pid, monitor} =
      spawn_monitor(fn ->
        send(parent, {ref, not Enum.any?(pids, &LiveViewCompat.async_in_flight?/1)})
      end)

    receive do
      {^ref, idle?} ->
        Process.demonitor(monitor, [:flush])
        idle?

      {:DOWN, ^monitor, :process, ^pid, _reason} ->
        false
    after
      timeout ->
        Process.exit(pid, :kill)

        # The DOWN comes after anything the process sent before dying.
        receive do
          {:DOWN, ^monitor, _type, _pid, _reason} -> :ok
        end

        receive do
          {^ref, _late} -> :ok
        after
          0 -> :ok
        end

        false
    end
  end
end
