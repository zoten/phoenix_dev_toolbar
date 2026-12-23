defmodule DemoWeb.Bank do
  @moduledoc false
  # The host code of the Postgres lock tests (ADR 20): outside the toolbar's own
  # namespace, so its frames are a query's origin.

  import Ecto.Query

  alias DemoWeb.PostgresRepo, as: Repo

  @doc "`SELECT ... FOR UPDATE` of one account."
  def lock(id) do
    Repo.all(from(a in "txn_accounts", where: a.id == ^id, select: a.id, lock: "FOR UPDATE"))
  end

  @doc "Like `lock/1`, failing at once when the row is taken."
  def lock_nowait(id) do
    Repo.all(
      from(a in "txn_accounts", where: a.id == ^id, select: a.id, lock: "FOR UPDATE NOWAIT")
    )
  end

  @doc "Adds to a balance through `Repo.update`: other params every time."
  def deposit(struct, amount) do
    change = Ecto.Changeset.change(struct, balance: struct.balance + amount)
    # Not a tail call: this line stays in the stacktrace.
    %_{} = updated = Repo.update!(change)
    updated
  end

  @doc """
  Locks `from` then `to`, running `between` after the first; once more when
  chosen as a deadlock's victim.
  """
  def move(from, to, between, try \\ 1) do
    Repo.transaction(fn ->
      lock(from)
      between.(try)
      lock(to)
    end)
  rescue
    error in Postgrex.Error ->
      case {error.postgres.code, try} do
        {:deadlock_detected, 1} -> move(from, to, between, 2)
        _other -> reraise error, __STACKTRACE__
      end
  end
end
