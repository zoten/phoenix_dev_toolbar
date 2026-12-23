defmodule DemoWeb.InteractionLive do
  @moduledoc false
  # A host LiveView whose events cause queries everywhere an interaction can
  # (ADR 13), and in the ways that can make a count wrong. Each query's SQL says
  # where it ran. A held process announces itself on the "interaction:probe"
  # topic, then waits for `:release`.
  use Phoenix.LiveView

  @topic "interaction:probe"

  @impl Phoenix.LiveView
  def mount(params, _session, socket) do
    _ = subscribe(connected?(socket))
    socket = assign(socket, :nested?, match?(%{"nested" => _}, params))
    {:ok, maybe_hold(socket, connected?(socket), params)}
  end

  defp subscribe(true), do: Phoenix.PubSub.subscribe(DemoWeb.PubSub, "interaction:reload")
  defp subscribe(false), do: :ok

  defp maybe_hold(socket, true, %{"mount_task" => _}), do: hold(socket, :mount_task)
  defp maybe_hold(socket, _connected?, _params), do: socket

  # "patch" lands here: a task started by handle_params.
  @impl Phoenix.LiveView
  def handle_params(%{"go" => _}, _uri, socket), do: {:noreply, hold(socket, :params_task)}
  def handle_params(_params, _uri, socket), do: {:noreply, socket}

  @impl Phoenix.LiveView
  def handle_event("reference", _params, socket) do
    query("callback_1")
    query("callback_2")
    _ = Phoenix.PubSub.broadcast(DemoWeb.PubSub, "interaction:reload", :reload)
    {:noreply, start_async(socket, :load, fn -> query("task") end)}
  end

  def handle_event("one", _params, socket) do
    query("one")
    {:noreply, socket}
  end

  def handle_event("held", _params, socket), do: {:noreply, hold(socket, :held)}

  def handle_event("assign", _params, socket) do
    {:noreply,
     assign_async(socket, :rows, fn ->
       query("assign_task")
       {:ok, %{rows: []}}
     end)}
  end

  def handle_event("await", _params, socket) do
    fn -> query("awaited") end |> Task.async() |> Task.await()
    {:noreply, socket}
  end

  def handle_event("patch", _params, socket) do
    query("callback")
    {:noreply, push_patch(socket, to: "/demo/interaction?go=1")}
  end

  # A message to itself whose handle_info starts a task.
  def handle_event("self_message", _params, socket) do
    query("callback")
    send(self(), :start_task)
    {:noreply, socket}
  end

  # A message to itself whose handle_info is busy until released.
  def handle_event("busy_info", _params, socket) do
    query("callback")
    send(self(), :busy)
    {:noreply, socket}
  end

  # A task that queries nothing: only its handle_async does.
  def handle_event("silent", _params, socket) do
    query("callback")
    {:noreply, start_async(socket, :load, fn -> wait() end)}
  end

  def handle_event("cancel", _params, socket), do: {:noreply, cancel_async(socket, :load)}

  # A task whose handle_async starts another one.
  def handle_event("chain", _params, socket),
    do: {:noreply, start_async(socket, :chain, fn -> query("first_task") end)}

  def handle_event("many", _params, socket),
    do: {:noreply, Enum.reduce(1..25, socket, &hold(&2, {:many, &1}))}

  # A detached process: it queries, waits, then queries again.
  def handle_event("detached", _params, socket) do
    query("callback")

    {:ok, _pid} =
      Task.start(fn ->
        query("detached_first")
        wait()
        query("detached_second")
      end)

    {:noreply, socket}
  end

  # Releases that process and waits for it, inside this callback.
  def handle_event("release_inside", %{"pid" => pid}, socket) do
    pid = pid |> String.to_charlist() |> :erlang.list_to_pid()
    ref = Process.monitor(pid)
    send(pid, :release)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    end

    query("callback_b")
    {:noreply, socket}
  end

  def handle_event("bad_sql", _params, socket) do
    query("bad \xff bytes")
    {:noreply, socket}
  end

  def handle_event("crash_later", _params, socket) do
    query("callback")
    send(self(), :crash)
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_info(:crash, _socket), do: raise("handle_info crash")

  # Messages of the traced reads (ADR 19): each runs what its name says.
  def handle_info({:query, label}, socket) do
    query(label)
    {:noreply, socket}
  end

  def handle_info(:quiet, socket), do: {:noreply, socket}

  # A task's query (`start_async` or detached) while this message runs.
  def handle_info({:release, task}, socket) do
    ref = Process.monitor(task)
    send(task, :release)

    receive do
      {:DOWN, ^ref, :process, ^task, _reason} -> :ok
    end

    query("releasing")
    {:noreply, socket}
  end

  def handle_info(:await, socket) do
    fn -> query("awaited") end |> Task.async() |> Task.await()
    {:noreply, socket}
  end

  def handle_info(:start_task, socket), do: {:noreply, hold(socket, :info_task)}

  def handle_info(:busy, socket) do
    wait()
    query("busy_info")
    {:noreply, socket}
  end

  def handle_info(:reload, socket) do
    query("handle_info")
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def handle_async(:load, _result, socket) do
    query("handle_async")
    {:noreply, socket}
  end

  def handle_async(:chain, _result, socket), do: {:noreply, hold(socket, :chained_task)}
  def handle_async(:held, _result, socket), do: {:noreply, socket}

  def handle_async(_key, _result, socket) do
    query("handle_async")
    {:noreply, socket}
  end

  @impl Phoenix.LiveView
  def render(assigns) do
    ~H"""
    <p>interaction</p>
    <.live_component module={DemoWeb.InteractionComponent} id="child" />
    {if @nested?, do: live_render(@socket, DemoWeb.InteractionChildLive, id: "nested-child")}
    """
  end

  defp hold(socket, name) do
    start_async(socket, name, fn ->
      wait()
      query(inspect(name))
    end)
  end

  defp wait do
    _ = Phoenix.PubSub.broadcast(DemoWeb.PubSub, @topic, {:task, self()})

    receive do
      :release -> :ok
    end
  end

  defp query(label) do
    _ = DemoWeb.SQLiteRepo.query!("SELECT 1 /* #{label} */", [], stacktrace: true)
    :ok
  end
end
