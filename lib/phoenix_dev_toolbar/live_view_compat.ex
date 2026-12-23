defmodule PhoenixDevToolbar.LiveViewCompat do
  @moduledoc false
  # The only module allowed to look inside `Phoenix.LiveView.Socket` (ADR 02).
  # Verified against LiveView 1.1 and 1.2; covered by the CI version matrix.

  require Logger

  alias Phoenix.LiveView.Channel
  alias Phoenix.LiveView.Socket
  alias PhoenixDevToolbar.LiveViewCompat
  alias PhoenixDevToolbar.Truncate

  @push_names 10
  @name_bytes 128
  @async_pids 20
  @warned {LiveViewCompat, :warned, :push_events}
  @warned_async {LiveViewCompat, :warned, :async}
  @warned_in_flight {LiveViewCompat, :warned, :in_flight}

  @type info :: %{
          id: String.t(),
          view: module(),
          connected?: boolean(),
          transport: pid() | nil,
          parent: pid() | nil,
          sticky?: boolean()
        }

  @spec info(Socket.t()) :: info()
  def info(%Socket{} = socket) do
    %{
      id: socket.id,
      view: socket.view,
      connected?: Phoenix.LiveView.connected?(socket),
      transport: socket.transport_pid,
      parent: socket.parent_pid,
      # The channel copies the client's "sticky" join param as is: nil for
      # clients that do not send it (Phoenix.LiveViewTest), so normalise.
      sticky?: socket.sticky? == true
    }
  end

  @doc """
  The view of a LiveView process, from the `{Phoenix.LiveView, view, topic}`
  process label LiveView sets (what `Phoenix.LiveView.Debug.list_liveviews/0`
  reads, without scanning every process). Panel only: reads another process.
  """
  @spec live_view_label(pid()) :: {:ok, module()} | :error
  def live_view_label(pid) when is_pid(pid) do
    case live_view_root(pid) do
      {:ok, view, _root} -> {:ok, view}
      :error -> :error
    end
  end

  @doc """
  The view and the DOM id of the LiveView root of a process: the label's topic
  is `"lv:" <> socket.id`, and `socket.id` is the id of the root element. Root
  is nil when the topic has another shape. Panel only: reads another process.
  """
  @spec live_view_root(pid()) :: {:ok, module(), String.t() | nil} | :error
  def live_view_root(pid) when is_pid(pid) do
    with [dictionary: dictionary] <- Process.info(pid, [:dictionary]),
         {_key, {Phoenix.LiveView, view, topic}} when is_atom(view) <-
           List.keyfind(dictionary, :"$process_label", 0) do
      {:ok, view, root_id(topic)}
    else
      _ -> :error
    end
  end

  defp root_id("lv:" <> id) when id != "", do: id
  defp root_id(_topic), do: nil

  @doc "True for a LiveView rendered inside another with `live_render/3`."
  @spec nested?(Socket.t()) :: boolean()
  def nested?(%Socket{parent_pid: parent}), do: is_pid(parent)

  @doc """
  Keys assigned since the last render, from `socket.assigns.__changed__`, or
  `:all` when change tracking is off. Never reads the values: they can hold the
  previous value of nested maps.
  """
  @spec changed_keys(Socket.t()) :: [atom()] | :all
  def changed_keys(%Socket{assigns: %{__changed__: changed}}) when is_map(changed),
    do: Map.keys(changed)

  def changed_keys(%Socket{}), do: :all

  @doc """
  Names of the events pushed with `Phoenix.LiveView.push_event/4` and not yet
  sent, in push order: at most #{@push_names}, each at most #{@name_bytes} bytes.
  Payloads are never read.

  Reads `socket.private.live_temp[:push_events]` (`[name, payload]` or
  `[name, payload, true]`, newest first), private to LiveView. Any other shape
  returns `:unavailable` and logs one warning per node, so a LiveView upgrade
  degrades the event log instead of breaking it.
  """
  @spec push_event_names(Socket.t()) :: {:ok, [String.t()]} | :unavailable
  def push_event_names(%Socket{private: %{live_temp: %{} = temp}}) do
    case Map.get(temp, :push_events) do
      nil -> {:ok, []}
      events when is_list(events) -> events |> newest(@push_names) |> names([])
      _other -> unavailable()
    end
  end

  def push_event_names(%Socket{}), do: unavailable()

  # The list is newest first: the first @push_names are the last pushed. Walking
  # them prepends, so the result is in push order.
  defp newest(events, n) do
    case proper_take(events, n, []) do
      {:ok, taken} -> taken
      :improper -> :improper
    end
  end

  defp proper_take(_rest, 0, acc), do: {:ok, Enum.reverse(acc)}
  defp proper_take([], _n, acc), do: {:ok, Enum.reverse(acc)}
  defp proper_take([event | rest], n, acc), do: proper_take(rest, n - 1, [event | acc])
  defp proper_take(_improper, _n, _acc), do: :improper

  defp names(:improper, _acc), do: unavailable()
  defp names([], acc), do: {:ok, acc}
  defp names([[name | _payload] | rest], acc), do: names(rest, [name(name) | acc])
  defp names(_improper, _acc), do: unavailable()

  defp name(name) when is_binary(name), do: Truncate.string(name, @name_bytes)
  defp name(name), do: name |> Truncate.inspect_value(limit: 5, printable_limit: 64) |> name()

  @doc """
  The pids of the async tasks in flight (`start_async`, `assign_async`,
  `stream_async`) of a LiveView or LiveComponent socket, at most #{@async_pids}.

  Reads `socket.private.live_async` (`key => {ref, pid, kind}`), private to
  LiveView. Any other shape gives `[]` and logs one warning per node.
  """
  @spec async_pids(Socket.t()) :: [pid()]
  def async_pids(%Socket{} = socket), do: socket |> async_tasks() |> Enum.map(&elem(&1, 0))

  @doc """
  `async_pids/1` with each task's ref, the one its `handle_async` is called
  with (ADR 19).
  """
  @spec async_tasks(Socket.t()) :: [{pid(), reference()}]
  def async_tasks(%Socket{private: %{live_async: %{} = async}}),
    do: async |> :maps.iterator() |> :maps.next() |> take_async(@async_pids, [])

  def async_tasks(%Socket{private: %{live_async: _other}}), do: async_unavailable()
  def async_tasks(%Socket{}), do: []

  @doc "Whether the socket holds more tasks than `async_pids/1` lists."
  @spec async_overflow?(Socket.t()) :: boolean()
  def async_overflow?(%Socket{private: %{live_async: %{} = async}}),
    do: map_size(async) > @async_pids

  def async_overflow?(%Socket{}), do: false

  @doc """
  Whether the LiveView process `pid` has async tasks in flight, its own or its
  LiveComponents'. A `GenServer.call` into the LiveView, without a timeout on
  LiveView 1.2: call it from a process that can be killed. A process that is
  gone has none.

  Uses `Phoenix.LiveView.Channel.async_pids/1`, private to LiveView (it copies
  no socket and no assigns). Without it, or with another answer, the tasks are
  unknown and reported as in flight, with one warning per node.
  """
  @spec async_in_flight?(pid()) :: boolean()
  def async_in_flight?(pid) when is_pid(pid) do
    case Code.ensure_loaded?(Channel) and function_exported?(Channel, :async_pids, 1) do
      true -> pid |> Channel.async_pids() |> in_flight()
      false -> in_flight(:unavailable)
    end
  catch
    :exit, _reason -> false
  end

  defp in_flight({:ok, pids}) when is_list(pids), do: pids != []

  defp in_flight(_other) do
    warn_once(@warned_in_flight, "async tasks of a LiveView unreadable", "live_async")
    true
  end

  # Walks the map entry by entry: a huge one never becomes a list.
  defp take_async(:none, _left, tasks), do: tasks
  defp take_async(_next, 0, tasks), do: tasks

  defp take_async({_key, {ref, pid, _kind}, iterator}, left, tasks)
       when is_pid(pid) and is_reference(ref),
       do: take_async(:maps.next(iterator), left - 1, [{pid, ref} | tasks])

  defp take_async(_other, _left, _tasks), do: async_unavailable()

  defp async_unavailable do
    warn_once(@warned_async, "async tasks unavailable", "live_async")
    []
  end

  defp unavailable do
    warn_once(@warned, "push_event names unavailable", "live_temp")
    :unavailable
  end

  defp warn_once(key, what, private) do
    case :persistent_term.get(key, false) do
      true ->
        :ok

      false ->
        :persistent_term.put(key, true)

        Logger.warning(
          "[phoenix_dev_toolbar] #{what}: phoenix_live_view " <>
            "#{Application.spec(:phoenix_live_view, :vsn)} changed socket.private.#{private}"
        )
    end
  end

  @doc """
  Whether `exception` is LiveView refusing to convert a live component to HTML
  (`Phoenix.LiveView.Component`'s `Phoenix.HTML.Safe` implementation): a
  rendered tree that holds a component is fine, it only cannot become iodata.
  LiveView has no public check, so this matches its message (1.1 and 1.2).
  """
  @spec component_to_html_error?(Exception.t()) :: boolean()
  def component_to_html_error?(%ArgumentError{message: message}),
    do: String.starts_with?(message, "cannot convert component")

  def component_to_html_error?(_exception), do: false

  @doc false
  @spec reset_warnings() :: :ok
  def reset_warnings do
    _ = :persistent_term.erase(@warned)
    _ = :persistent_term.erase(@warned_async)
    _ = :persistent_term.erase(@warned_in_flight)
    :ok
  end
end
