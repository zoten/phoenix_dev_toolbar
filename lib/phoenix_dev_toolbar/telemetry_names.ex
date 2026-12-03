defmodule PhoenixDevToolbar.TelemetryNames do
  @moduledoc false

  # Resolves the event names the Telemetry plugin attaches to (ADR 18).
  # `:telemetry` has no wildcard attach: prefixes are matched against candidate
  # names gathered from the host's metrics module, the handlers already
  # attached and discovery pins. Runs at attach time only, never in a handler.

  @type name :: :telemetry.event_name()

  # Prefix matches never sweep these in: VM and poller measurements fire in
  # their own processes, Phoenix events belong to the built-in plugins.
  @deny [[:phoenix], [:vm], [:telemetry_poller]]
  # Never attached, even when listed: the toolbar must not record itself.
  @own [:phoenix_dev_toolbar]
  @max_events 200

  @doc """
  The names to attach and how many were dropped by `max_events:`. Explicit
  `events:` come first, in order, then the `sources` matching `prefixes:`. A
  span edge resolves to its `:stop` and `:exception` (a `:start` is never
  recorded). `exclude:` (names or prefixes) applies to both, the deny prefixes
  to prefix matches only.
  """
  @spec resolve(keyword(), [term()]) :: {[name()], non_neg_integer()}
  def resolve(opts, sources) do
    exclude = Keyword.get(opts, :exclude, [])
    prefixes = Keyword.get(opts, :prefixes, [])

    matched =
      for name <- sources,
          name?(name),
          Enum.any?(prefixes, &List.starts_with?(name, &1)),
          not denied?(name),
          do: name

    names =
      (Keyword.get(opts, :events, []) ++ matched)
      |> Enum.flat_map(&expand/1)
      |> Enum.reject(&(List.starts_with?(&1, @own) or excluded?(&1, exclude)))
      |> Enum.uniq()

    max = Keyword.get(opts, :max_events, @max_events)
    {Enum.take(names, max), max(length(names) - max, 0)}
  end

  @doc "The event names of a `Telemetry.Metrics` style module's `metrics/0`."
  @spec metric_names(module()) :: {:ok, [name()]} | {:error, String.t()}
  def metric_names(module) do
    case Code.ensure_loaded?(module) and function_exported?(module, :metrics, 0) do
      true -> {:ok, for(%{event_name: name} <- module.metrics(), name?(name), do: name)}
      false -> {:error, "#{inspect(module)} does not define metrics/0"}
    end
  catch
    kind, reason ->
      {:error, "#{inspect(module)}.metrics/0 failed: " <> Exception.format_banner(kind, reason)}
  end

  @doc "The names other handlers are attached to, the toolbar's own excluded."
  @spec attached_names() :: [name()]
  def attached_names do
    for %{id: id, event_name: name} <- :telemetry.list_handlers([]),
        not match?({PhoenixDevToolbar.Collector, _}, id),
        uniq: true,
        do: name
  end

  defp expand(name) do
    case Enum.reverse(name) do
      [edge | base] when edge in [:start, :stop, :exception] ->
        [Enum.reverse(base, [:stop]), Enum.reverse(base, [:exception])]

      _other ->
        [name]
    end
  end

  defp denied?(name), do: Enum.any?(@deny, &List.starts_with?(name, &1))
  defp excluded?(name, exclude), do: Enum.any?(exclude, &List.starts_with?(name, &1))

  defp name?([_ | _] = name), do: Enum.all?(name, &is_atom/1)
  defp name?(_other), do: false
end
