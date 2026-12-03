defmodule PhoenixDevToolbar.Truncate do
  @moduledoc """
  Bounds payloads before they are stored ([ADR 03](https://github.com/zoten/phoenix_dev_toolbar/blob/main/adr/03-event-storage.md)): plugins use these helpers
  in `c:PhoenixDevToolbar.Plugin.collect/3`, which runs inside host processes.
  Every function is pure, cheap on small inputs and bounded on large ones.
  `redact/2` hides the values of sensitive keys (`config :phoenix_dev_toolbar,
  redact: [...]`, by default keys containing "password", "token" or "secret").
  """

  alias PhoenixDevToolbar.Config

  @inspect_opts [limit: 50, printable_limit: 1024, charlists: :as_lists]
  @sql_limit 8192
  @string_limit 2048
  @frames 10
  @redacted "[REDACTED]"
  @list_items 50
  # Total nodes `redact/2` walks, whatever the value's shape: 50 entries per
  # container alone would allow 50^depth nodes. The budget also bounds the
  # recursion depth (one node per level at least), so there is no depth cap.
  @redact_nodes 1000
  # Key names are matched on their first bytes only (a key can be a huge binary).
  @key_prefix 256
  @default_redact ["password", "token", "secret"]
  @own_frames [:telemetry, PhoenixDevToolbar]
  # Assigns diff of one callback (ADR 03): about 4 KB at most.
  @change_keys 20
  @change_values 10
  @change_inspect [limit: 20, printable_limit: 256, charlists: :as_lists]
  @change_bytes 360
  # A preview walks at most @preview_nodes nodes and @preview_width items per
  # container, whatever the value's size: assigns can be huge (ADR 03).
  @preview_nodes 200
  @preview_width 20
  @cut "…"
  @snapshot_keys 100

  @type changes :: %{keys: [term()], values: %{term() => String.t()}, omitted: non_neg_integer()}

  @doc """
  Inspects a value with the toolbar limits.

      iex> PhoenixDevToolbar.Truncate.inspect_value(Enum.to_list(1..60)) |> String.ends_with?("...]")
      true

  """
  @spec inspect_value(term(), keyword()) :: String.t()
  def inspect_value(value, opts \\ []), do: inspect(value, Keyword.merge(@inspect_opts, opts))

  @doc """
  Caps a SQL string at #{@sql_limit} bytes.

      iex> PhoenixDevToolbar.Truncate.sql("SELECT 1")
      "SELECT 1"

      iex> PhoenixDevToolbar.Truncate.sql(nil)
      nil

  """
  @spec sql(String.t() | nil) :: String.t() | nil
  def sql(nil), do: nil
  def sql(sql) when is_binary(sql) and byte_size(sql) <= @sql_limit, do: sql
  def sql(sql) when is_binary(sql), do: valid_prefix(sql, @sql_limit) <> " [truncated]"

  @doc """
  Cuts `text` to at most `limit` bytes on a UTF-8 boundary, without a marker.

      iex> PhoenixDevToolbar.Truncate.prefix("héllo", 2)
      "h"

  """
  @spec prefix(String.t(), non_neg_integer()) :: String.t()
  def prefix(text, limit) when is_binary(text) and byte_size(text) <= limit, do: text
  def prefix(text, limit) when is_binary(text), do: valid_prefix(text, limit)

  @doc """
  Caps any text (exception messages, banners) at `limit` bytes, #{@string_limit} by default.

      iex> PhoenixDevToolbar.Truncate.string("boom")
      "boom"

      iex> "x" |> String.duplicate(3000) |> PhoenixDevToolbar.Truncate.string() |> byte_size()
      2060

  """
  @spec string(String.t(), pos_integer()) :: String.t()
  def string(text, limit \\ @string_limit) when is_binary(text), do: cap(text, limit)

  @doc """
  Formats an exception, throw or exit as a bounded one line banner.
  `Exception.format_banner/2` inspects throw and exit reasons without limits.

      iex> PhoenixDevToolbar.Truncate.banner(:error, %RuntimeError{message: "bad"})
      "** (RuntimeError) bad"

      iex> PhoenixDevToolbar.Truncate.banner(:throw, :oops)
      "** (throw) :oops"

  """
  @spec banner(:error | :exit | :throw, term()) :: String.t()
  def banner(kind, reason) do
    format_banner(kind, reason)
  catch
    # A third party exception's message/1 can itself raise, throw or exit.
    _kind, _reason -> "** (#{inspect_value(error_module(reason))}) <message unavailable>"
  end

  defp format_banner(:error, reason), do: :error |> Exception.format_banner(reason) |> string()
  defp format_banner(kind, reason), do: string("** (#{kind}) " <> inspect_value(reason))

  defp error_module(%{__struct__: module}), do: module
  defp error_module(_reason), do: :error

  @doc """
  Formats the first #{@frames} stacktrace frames that do not belong to the
  toolbar, to `:telemetry` or to the extra `skip` modules and namespaces (an
  Elixir module skips itself and every module nested under it).

      iex> PhoenixDevToolbar.Truncate.stacktrace([{MyApp.Users, :list, 0, [file: ~c"lib/users.ex", line: 3]}])
      ["lib/users.ex:3: MyApp.Users.list/0"]

      iex> PhoenixDevToolbar.Truncate.stacktrace([{Ecto.Repo.Queryable, :all, 3, []}], [Ecto])
      []

      iex> PhoenixDevToolbar.Truncate.stacktrace([{:proc_lib, :init_p, 3, []}], [:proc_lib])
      []

      iex> PhoenixDevToolbar.Truncate.stacktrace(nil)
      []

      iex> frame = {MyApp.Live, :handle_event, ["save", %{"password" => "hunter2"}], []}
      iex> PhoenixDevToolbar.Truncate.stacktrace([frame])
      ["MyApp.Live.handle_event/2"]

  """
  @spec stacktrace(Exception.stacktrace() | nil | term(), [module()]) :: [String.t()]
  def stacktrace(frames, skip \\ [])
  def stacktrace(nil, _skip), do: []
  # Ecto passes the `stacktrace: true` option through for raw `query/3`.
  def stacktrace(true, _skip), do: []

  def stacktrace(frames, skip) when is_list(frames) do
    frames |> request_frames(skip) |> Enum.map(&format_frame/1)
  end

  # Metadata from `:telemetry` is unchecked: anything else than a list is empty.
  def stacktrace(_other, _skip), do: []

  defp request_frames(frames, skip) do
    skip = @own_frames ++ skip

    frames
    |> Stream.reject(&skipped_frame?(&1, skip))
    |> Enum.take(@frames)
  end

  @doc """
  Formats the stacktrace of a crash: like `stacktrace/2`, then cut after the
  last frame of the host's own code plus the one frame that follows (the
  framework frames below it say nothing new), at most #{@frames} frames. The
  order is kept.

  `host?` tells whether a module is host code (`Collector.host_module?/1`). With
  `nil` or no host frame in the stacktrace, the first #{@frames} frames are kept.

      iex> frames = [{MyApp.A, :f, 0, []}, {Phoenix.Diff, :g, 0, []}, {MyApp.B, :h, 0, []}, {Phoenix.Diff, :i, 0, []}, {:gen_server, :j, 0, []}]
      iex> host? = fn module -> module in [MyApp.A, MyApp.B] end
      iex> PhoenixDevToolbar.Truncate.exception_stacktrace(frames, host?)
      ["MyApp.A.f/0", "Phoenix.Diff.g/0", "MyApp.B.h/0", "Phoenix.Diff.i/0"]

  """
  @spec exception_stacktrace(Exception.stacktrace() | nil, (module() -> boolean()) | nil) ::
          [String.t()]
  def exception_stacktrace(nil, _host?), do: []

  def exception_stacktrace(frames, host?) when is_list(frames) do
    frames |> crash_frames(host?) |> Enum.map(&format_frame/1)
  end

  defp crash_frames(frames, host?) do
    frames
    |> Enum.reject(&skipped_frame?(&1, @own_frames))
    |> cut_after_host(host?)
    |> Enum.take(@frames)
  end

  # The call arguments of the frames `exception_stacktrace/2` keeps, one entry per
  # frame (nil or a redacted, bounded string), or nil when `settings` is nil (the
  # default, `Config.stack_args/1`) or no frame carried arguments (ADR 03).
  # Exception path only; never raises.
  @doc false
  @spec exception_stack_args(
          Exception.stacktrace() | nil,
          (module() -> boolean()) | nil,
          Config.stack_args() | nil
        ) :: [String.t() | nil] | nil
  def exception_stack_args(frames, host?, settings) when is_list(frames) and is_map(settings),
    do: frames |> crash_frames(host?) |> frames_args(settings)

  def exception_stack_args(_frames, _host?, _settings), do: nil

  # Like `exception_stack_args/3` for the frames `stacktrace/2` keeps.
  @doc false
  @spec stack_args(Exception.stacktrace() | nil, [module()], Config.stack_args() | nil) ::
          [String.t() | nil] | nil
  def stack_args(frames, skip, settings) when is_list(frames) and is_map(settings),
    do: frames |> request_frames(skip) |> frames_args(settings)

  def stack_args(_frames, _skip, _settings), do: nil

  defp frames_args(frames, settings) do
    base = stack_keys(settings)
    args = Enum.map(frames, &frame_args(&1, settings, base))

    case Enum.any?(args) do
      true -> args
      false -> nil
    end
  rescue
    _ -> nil
  end

  @stack_args_keys ["cookie", "authorization", "session"]

  # The redacted, bounded (`settings.bytes`) call arguments of one frame, or nil:
  # the frame has none (an arity), or a `:hide` rule matches. The most specific
  # rule wins: `{m, f, arity}`, `{m, f}`, then `m`; its keys come on top of the
  # defaults, `redact:` and `stack_args` `redact:`.
  @doc false
  @spec frame_args(tuple(), Config.stack_args()) :: String.t() | nil
  def frame_args(frame, settings), do: frame_args(frame, settings, stack_keys(settings))

  defp frame_args({module, fun, args, _location}, settings, base) when is_list(args) do
    case rule(settings.rules, module, fun, length(args)) do
      :hide -> nil
      rule_keys -> preview(args, settings.bytes, base ++ List.wrap(rule_keys))
    end
  end

  defp frame_args(_frame, _settings, _base), do: nil

  # A conn argument carries cookies, headers and the session: always redacted
  # on top of the defaults, `redact:` and `stack_args` `redact:`.
  defp stack_keys(settings),
    do: lowered_redact_keys() ++ @stack_args_keys ++ settings.redact

  defp rule(rules, module, fun, arity) do
    Map.get(rules, {module, fun, arity}) || Map.get(rules, {module, fun}) ||
      Map.get(rules, module)
  end

  @doc """
  The origin of a crash: its first host frame, formatted, else its first frame
  (the toolbar's own frames skipped), else nil. See `exception_stacktrace/2`.
  """
  @spec exception_origin(Exception.stacktrace() | nil, (module() -> boolean()) | nil) ::
          String.t() | nil
  def exception_origin(nil, _host?), do: nil

  def exception_origin(frames, host?) when is_list(frames) do
    frames = Enum.reject(frames, &skipped_frame?(&1, @own_frames))

    case Enum.find(frames, &host_frame?(&1, host?)) || List.first(frames) do
      nil -> nil
      frame -> format_frame(frame)
    end
  end

  # A `FunctionClauseError` (and some `:undef`) frame carries the call's
  # arguments instead of the arity: formatting would inspect params and the
  # whole socket or conn, unredacted. Print the arity only, and cap the line.
  defp format_frame({module, fun, args, location}) when is_list(args),
    do: format_frame({module, fun, length(args), location})

  defp format_frame({module, fun, arity, _location} = frame)
       when is_atom(module) and is_atom(fun) and is_integer(arity),
       do: frame |> Exception.format_stacktrace_entry() |> string()

  defp format_frame({fun, args, _location} = frame) when is_function(fun) and is_list(args),
    do: frame |> Exception.format_stacktrace_entry() |> string()

  defp format_frame({fun, arity, _location} = frame) when is_function(fun) and is_integer(arity),
    do: frame |> Exception.format_stacktrace_entry() |> string()

  # Not a frame at all: bounded inspect, never a raise.
  defp format_frame(other), do: other |> inspect_value() |> string()

  defp cut_after_host(frames, nil), do: frames

  defp cut_after_host(frames, host?) do
    case Enum.find_index(Enum.reverse(frames), &host_frame?(&1, host?)) do
      nil -> frames
      from_end -> Enum.take(frames, length(frames) - from_end + 1)
    end
  end

  defp host_frame?({module, _fun, _arity, _location}, host?) when is_atom(module),
    do: is_function(host?, 1) and host?.(module)

  defp host_frame?(_frame, _host?), do: false

  @doc """
  Replaces the value of sensitive keys with `"#{@redacted}"`.

  A key is sensitive when its name (atom or string, case insensitive, the first
  #{@key_prefix} bytes of it) contains one of `keys`. Walks maps, structs,
  keyword lists, lists and tuples, at most #{@list_items} entries per container
  and #{@redact_nodes} nodes in total, so the cost does not depend on the value.

  Contract: a sensitive key's value is `"#{@redacted}"`; anything the walk does
  not reach is replaced by `"#{@cut}"`, never returned as is. The rest of a list
  or tuple becomes a final `"#{@cut}"` element (so does the tail of an improper
  list), the rest of a map becomes a `"#{@cut}" => "#{@cut}"` entry, and a struct
  with more than #{@list_items} fields becomes a plain map with that entry.
  Scalars, including large binaries, are returned as they are (they are cheap;
  `inspect_value/2` bounds their size). Key matching only sees map, struct and
  keyword keys: a bare `{"password", "x"}` tuple outside a list, a charlist key
  and a secret inside a string value are not recognised.

      iex> PhoenixDevToolbar.Truncate.redact(%{"user" => %{"password" => "hunter2", "name" => "Ada"}})
      %{"user" => %{"password" => "[REDACTED]", "name" => "Ada"}}

      iex> PhoenixDevToolbar.Truncate.redact([api_token: "abc", page: 1])
      [api_token: "[REDACTED]", page: 1]

      iex> PhoenixDevToolbar.Truncate.redact({:login, %{password: "hunter2"}})
      {:login, %{password: "[REDACTED]"}}

      iex> PhoenixDevToolbar.Truncate.redact([%{password: "hunter2"} | :tail])
      [%{password: "[REDACTED]"}, "…"]

  """
  @spec redact(term(), [String.t() | atom()]) :: term()
  def redact(value, keys \\ redact_keys()) do
    {redacted, _budget} =
      do_redact(value, Enum.map(keys, &(&1 |> to_string() |> String.downcase())), @redact_nodes)

    redacted
  end

  @doc false
  # Bounded diff of the assigns changed by a callback (LiveView plugin).
  #
  # Lists at most @change_keys of the changed `keys` (sorted; `:all` means every
  # assign) and inspects, redacted, the values of the first @change_values, each
  # capped at @change_bytes bytes. `:flash` is listed without its value.
  # `omitted` counts the keys left out.
  @spec changes(map(), [term()] | :all) :: changes()
  def changes(assigns, :all) when is_map(assigns), do: changes(assigns, Map.keys(assigns))

  def changes(assigns, keys) when is_map(assigns) and is_list(keys) do
    {shown, rest} = keys |> List.delete(:__changed__) |> Enum.sort() |> Enum.split(@change_keys)
    redact = lowered_redact_keys()

    values =
      for key <- Enum.take(shown, @change_values),
          key != :flash,
          is_map_key(assigns, key),
          into: %{},
          do: {key, change_value(key, Map.fetch!(assigns, key), redact)}

    %{keys: shown, values: values, omitted: length(rest)}
  end

  @doc false
  @spec redact_keys() :: [String.t() | atom()]
  def redact_keys do
    configured = Application.get_env(:phoenix_dev_toolbar, :redact, [])
    Enum.uniq(@default_redact ++ List.wrap(configured))
  end

  defp change_value(key, value, redact) do
    case sensitive?(key, redact) do
      true -> inspect_value(@redacted)
      false -> preview(value, @change_bytes, redact)
    end
  end

  @doc false
  # Bounded, redacted view of a whole assigns map for the assigns inspector: at
  # most @snapshot_keys assigns (sorted by key), each through `preview/3`.
  # Runs in the panel's task, never in a host process.
  @spec snapshot(map()) :: %{entries: [{term(), String.t()}], omitted: non_neg_integer()}
  def snapshot(assigns) when is_map(assigns) do
    redact = lowered_redact_keys()

    {shown, rest} =
      assigns
      |> Map.keys()
      |> List.delete(:__changed__)
      |> Enum.sort()
      |> Enum.split(@snapshot_keys)

    entries =
      for key <- shown do
        case sensitive?(key, redact) do
          true -> {key, inspect_value(@redacted)}
          false -> {key, preview(Map.fetch!(assigns, key), @change_bytes, redact)}
        end
      end

    %{entries: entries, omitted: length(rest)}
  end

  @doc """
  Redacted, bounded inspect of any value, at most `bytes` long.

  Unlike `redact/2`, the cost does not depend on the value: at most
  #{@preview_nodes} nodes and #{@preview_width} items per container are walked,
  and whatever is not walked is replaced by `"#{@cut}"`, so a sensitive key
  deep in a large value is cut, never shown.

      iex> PhoenixDevToolbar.Truncate.preview(%{user: %{password: "hunter2"}})
      ~s(%{user: %{password: "[REDACTED]"}})

      iex> PhoenixDevToolbar.Truncate.preview(Enum.to_list(1..30))
      "[1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 12, 13, 14, 15, 16, 17, 18, 19, 20, ...]"

  """
  @spec preview(term(), pos_integer(), [String.t()]) :: String.t()
  def preview(value, bytes \\ @change_bytes, redact \\ lowered_redact_keys()) do
    {pruned, _budget} = prune(value, @preview_nodes, redact)
    pruned |> inspect_value(@change_inspect) |> string(bytes)
  end

  @doc """
  Whether a key's name matches the redact list (case insensitive, on its
  first bytes): show its value as `"#{@redacted}"`. Keys that are not atoms
  or binaries never match.

      iex> PhoenixDevToolbar.Truncate.sensitive_key?(:api_token)
      true

      iex> PhoenixDevToolbar.Truncate.sensitive_key?("user_id")
      false

  """
  @spec sensitive_key?(term()) :: boolean()
  def sensitive_key?(key), do: sensitive_key?(key, lowered_redact_keys())

  @doc false
  # For callers checking many keys: compute `lowered_redact_keys/0` once.
  @spec sensitive_key?(term(), [String.t()]) :: boolean()
  def sensitive_key?(key, redact), do: sensitive?(key, redact)

  @doc false
  @spec lowered_redact_keys() :: [String.t()]
  def lowered_redact_keys, do: Enum.map(redact_keys(), &(&1 |> to_string() |> String.downcase()))

  defp prune(_value, budget, _keys) when budget <= 0, do: {@cut, 0}

  # Structs made of scalars only (dates, decimals) keep their own Inspect, unless
  # a field name is sensitive.
  defp prune(%{__struct__: _} = struct, budget, keys) do
    case Enum.any?(Map.to_list(struct), &walk_field?(&1, keys)) do
      true -> prune_fields(struct, budget - 1, keys)
      false -> {struct, budget - 1}
    end
  end

  defp prune(%{} = map, budget, keys) do
    {pairs, budget} =
      map
      |> first_entries(@preview_width)
      |> Enum.map_reduce(budget - 1, &prune_pair(&1, &2, keys))

    pruned = Map.new(pairs)

    case map_size(map) > @preview_width do
      true -> {Map.put(pruned, @cut, @cut), budget}
      false -> {pruned, budget}
    end
  end

  defp prune(list, budget, keys) when is_list(list) do
    case proper_split(list, @preview_width) do
      {:ok, head, rest} ->
        {items, budget} = Enum.map_reduce(head, budget - 1, &prune_item(&1, &2, keys))
        {items ++ cut_marker(rest), budget}

      :improper ->
        {@cut, budget - 1}
    end
  end

  defp prune(tuple, budget, keys) when is_tuple(tuple) do
    shown = min(tuple_size(tuple), @preview_width)
    head = for index <- 0..(shown - 1)//1, do: elem(tuple, index)
    {items, budget} = Enum.map_reduce(head, budget - 1, &prune_item(&1, &2, keys))
    {List.to_tuple(items ++ cut_marker(tuple_size(tuple) > shown)), budget}
  end

  defp prune(value, budget, _keys), do: {value, budget - 1}

  # A struct keeps every field (derived Inspect implementations expect them):
  # fields past the budget become "…".
  defp prune_fields(struct, budget, keys) do
    struct
    |> Map.from_struct()
    |> Enum.reduce({struct, budget}, fn {key, value}, {acc, left} ->
      {{_key, pruned}, left} = prune_pair({key, value}, left, keys)
      {Map.put(acc, key, pruned), left}
    end)
  end

  defp prune_pair({key, value}, budget, keys) do
    case sensitive?(key, keys) do
      true ->
        {{key, @redacted}, budget - 1}

      false ->
        {pruned, budget} = prune(value, budget, keys)
        {{key, pruned}, budget}
    end
  end

  defp prune_item({key, _value} = pair, budget, keys) when is_atom(key) or is_binary(key),
    do: prune_pair(pair, budget, keys)

  defp prune_item(item, budget, keys), do: prune(item, budget, keys)

  defp cut_marker(rest) when rest in [[], false], do: []
  defp cut_marker(_rest), do: [@cut]

  defp walk_field?({key, value}, keys), do: container?(value) or sensitive?(key, keys)

  defp container?(value) when is_map(value) or is_list(value) or is_tuple(value), do: true
  defp container?(_value), do: false

  defp cap(text, limit) when byte_size(text) <= limit, do: text
  defp cap(text, limit), do: valid_prefix(text, limit) <> " [truncated]"

  # Nothing unvisited is returned as is: what the walk does not reach is @cut.
  defp do_redact(_value, _keys, budget) when budget <= 0, do: {@cut, 0}

  # Maps and structs: only the first @list_items entries (iteration order) are
  # walked and kept, the rest becomes a "…" entry. A struct with more fields
  # than that is a plain map afterwards (its Inspect would expect every field).
  defp do_redact(%{} = map, keys, budget) do
    {pairs, budget} =
      map
      |> first_entries(@list_items + 1)
      |> Enum.reject(fn {key, _value} -> key == :__struct__ end)
      |> Enum.take(@list_items)
      |> Enum.map_reduce(budget - 1, fn {key, value}, left ->
        {value, left} = redact_pair(key, value, keys, left)
        {{key, value}, left}
      end)

    {rebuild(map, pairs), budget}
  end

  defp do_redact(list, keys, budget) when is_list(list) do
    {head, cut?} = redact_split(list, @list_items, [])
    {items, budget} = Enum.map_reduce(head, budget - 1, &redact_item(&1, keys, &2))
    {items ++ cut_marker(cut?), budget}
  end

  # Tuples (messages, {:ok, value} results): the first @list_items elements.
  defp do_redact(tuple, keys, budget) when is_tuple(tuple) do
    shown = min(tuple_size(tuple), @list_items)
    head = for index <- 0..(shown - 1)//1, do: elem(tuple, index)
    {items, budget} = Enum.map_reduce(head, budget - 1, &do_redact(&1, keys, &2))
    {List.to_tuple(items ++ cut_marker(tuple_size(tuple) > shown)), budget}
  end

  defp do_redact(value, _keys, budget), do: {value, budget - 1}

  defp rebuild(map, pairs) do
    cut? = map_size(map) - struct_key(map) > length(pairs)
    walked = Map.new(pairs)

    case {cut?, map} do
      {true, _map} -> Map.put(walked, @cut, @cut)
      {false, %{__struct__: _}} -> Map.merge(map, walked)
      {false, _map} -> walked
    end
  end

  defp struct_key(%{__struct__: _}), do: 1
  defp struct_key(_map), do: 0

  # Splits off the first `n` items of a list; the flag says whether anything
  # (items or an improper tail) was left out.
  defp redact_split([], _n, acc), do: {Enum.reverse(acc), false}
  defp redact_split([item | rest], n, acc) when n > 0, do: redact_split(rest, n - 1, [item | acc])
  defp redact_split(_rest, _n, acc), do: {Enum.reverse(acc), true}

  defp first_entries(map, n), do: map |> :maps.iterator() |> take_entries(n, [])

  defp take_entries(_iterator, 0, acc), do: acc

  defp take_entries(iterator, n, acc) do
    case :maps.next(iterator) do
      {key, value, next} -> take_entries(next, n - 1, [{key, value} | acc])
      :none -> acc
    end
  end

  defp redact_item({key, value}, keys, budget) when is_atom(key) or is_binary(key) do
    {value, budget} = redact_pair(key, value, keys, budget)
    {{key, value}, budget}
  end

  defp redact_item(value, keys, budget), do: do_redact(value, keys, budget)

  defp redact_pair(key, value, keys, budget) do
    case sensitive?(key, keys) do
      true -> {@redacted, budget - 1}
      false -> do_redact(value, keys, budget)
    end
  end

  defp sensitive?(key, keys) when is_atom(key) or is_binary(key) do
    name = key |> key_prefix() |> String.downcase()
    Enum.any?(keys, &String.contains?(name, &1))
  end

  defp sensitive?(_key, _keys), do: false

  # Atoms are at most 255 characters; a binary key can be any size.
  defp key_prefix(key) when is_atom(key), do: Atom.to_string(key)
  defp key_prefix(key) when byte_size(key) <= @key_prefix, do: key
  defp key_prefix(key), do: valid_prefix(key, @key_prefix)

  # Splits a list into its first `n` items and the rest, refusing improper lists.
  defp proper_split(list, n), do: proper_split(list, n, [])

  defp proper_split([], _n, acc), do: {:ok, Enum.reverse(acc), []}
  defp proper_split([_ | _] = rest, 0, acc), do: {:ok, Enum.reverse(acc), rest}
  defp proper_split([item | rest], n, acc), do: proper_split(rest, n - 1, [item | acc])
  defp proper_split(_improper, _n, _acc), do: :improper

  defp skipped_frame?({module, _fun, _arity, _location}, skip) when is_atom(module) do
    name = Atom.to_string(module)
    Enum.any?(skip, &(module == &1 or String.starts_with?(name, Atom.to_string(&1) <> ".")))
  end

  defp skipped_frame?(_frame, _skip), do: false

  # Cuts at `limit` bytes without splitting a UTF-8 codepoint (at most 3 bytes
  # back). Binaries that are not UTF-8 at all are cut at `limit`.
  defp valid_prefix(binary, limit), do: valid_prefix(binary, limit, 0)

  defp valid_prefix(binary, limit, back) when back > 3 or back > limit,
    do: binary_part(binary, 0, limit)

  defp valid_prefix(binary, limit, back) do
    prefix = binary_part(binary, 0, limit - back)

    case String.valid?(prefix) do
      true -> prefix
      false -> valid_prefix(binary, limit, back + 1)
    end
  end
end
