defmodule PhoenixDevToolbar.TxnEvents do
  @moduledoc false
  # Ecto query events shaped as the collector stores them, on a clock in
  # milliseconds, for the transaction and lock tests (ADR 20).

  alias PhoenixDevToolbar.Event

  @t0 1_800_000_000_000_000

  @doc """
  A query of process `who` (an atom or a pid) ending at `ms`, `opts[:took]`
  milliseconds long (default 1). `queued: true` is a query that checked a
  connection out; `queue:` is how many of its milliseconds waited for it.
  """
  def query(seq, who, ms, sql, opts \\ []) do
    took = round(Keyword.get(opts, :took, 1) * 1000)
    params = Keyword.get(opts, :params, [])

    times = times(took, opts[:queue], Keyword.get(opts, :queued, false))

    data = %{
      repo: Keyword.get(opts, :repo, DemoWeb.PostgresRepo),
      sql: sql,
      params: Keyword.get_lazy(opts, :preview, fn -> inspect(params, charlists: :as_lists) end),
      result: Keyword.get(opts, :result, {:ok, 1}),
      times: times,
      pids: [who],
      stacktrace: List.wrap(opts[:at] && "lib/app.ex:#{opts[:at]}: App.run/0"),
      explain: Keyword.get_lazy(opts, :explain, fn -> explain(sql, params) end)
    }

    # `where:` is what the collector keeps of a write: {position, value} pairs.
    data =
      case opts[:where] do
        nil -> data
        kept -> Map.put(data, :where_params, kept)
      end

    data =
      case opts[:tail] do
        nil -> data
        tail -> Map.put(data, :sql_tail, tail)
      end

    %Event{
      plugin: :ecto,
      kind: :query,
      sid: Keyword.get(opts, :sid, to_string(inspect(who))),
      seq: seq,
      at: @t0 + round(ms * 1000),
      duration: took,
      data: data
    }
  end

  defp times(_took, nil, false), do: %{}
  defp times(took, nil, true), do: %{query_time: took, queue_time: 0}

  defp times(took, queue, _queued?) do
    queue = round(queue * 1000)
    %{query_time: took - queue, queue_time: queue}
  end

  def begin(seq, who, ms, opts \\ []),
    do: query(seq, who, ms, "begin", Keyword.put_new(opts, :queued, true))

  def commit(seq, who, ms, opts \\ []), do: query(seq, who, ms, "commit", opts)
  def rollback(seq, who, ms, opts \\ []), do: query(seq, who, ms, "rollback", opts)

  def for_update(table), do: ~s|SELECT x."id" FROM "#{table}" AS x WHERE (x."id" = $1) FOR UPDATE|

  def error(code, name), do: {:error, "ERROR #{code} (#{name}) boom"}

  defp explain("SELECT" <> _, params), do: {:ok, params}
  defp explain(_sql, _params), do: {:no, :not_select}
end
