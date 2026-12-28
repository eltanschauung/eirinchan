defmodule EirinchanWeb.FragmentCache do
  @moduledoc false

  use GenServer

  @table __MODULE__
  @retry_attempts 2
  @default_max_entries 5_000
  @default_ttl_ms 5 * 60 * 1_000
  @supervisor_wait_attempts 200
  @supervisor_wait_ms 5
  @max_namespace_generations 512

  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @impl true
  def init(:ok) do
    {:ok, new_generation_state(%{table: create_table(), order: new_order()})}
  end

  def fetch_or_store(key, fun) when is_function(fun, 0) do
    {value, _} = fetch_with_result(key, fn -> {fun.(), nil} end)
    value
  end

  # Return request-local work to the caller on a miss. Only the first
  # element crosses the process boundary or enters the shared cache.
  def fetch_with_result(key, fun) when is_function(fun, 0) do
    fetch_or_store(key, fun, @retry_attempts)
  end

  # Capture one generation before loading the missing values together.
  # A concurrent invalidation fences the entire batch.
  def fetch_many(keys, load) do
    ensure_table()

    {hits, missing} =
      Enum.reduce(keys, {%{}, []}, fn key, {hits, missing} ->
        case lookup_fresh(key) do
          {:ok, {:hit, value}} -> {Map.put(hits, key, value), missing}
          _ -> {hits, [key | missing]}
        end
      end)

    if missing == [] do
      hits
    else
      generation = owner_call(:generation, @retry_attempts)
      values = load.(missing)

      Enum.each(values, fn {key, value} ->
        owner_call({:store_if_current, key, value, generation}, @retry_attempts)
      end)

      Map.merge(hits, values)
    end
  end

  def clear, do: clear(@retry_attempts)

  def delete_namespace(namespace), do: delete_namespaces([namespace])

  def delete_namespaces([]), do: :ok

  def delete_namespaces(namespaces) when is_list(namespaces) do
    delete_namespaces(MapSet.new(namespaces), @retry_attempts)
  end

  def size do
    ensure_table()
    :ets.info(@table, :size)
  end

  @impl true
  def handle_call(:ensure_table, _from, state) do
    {:reply, :ok, ensure_state_table(state)}
  end

  def handle_call(:generation, _from, state) do
    state = ensure_state_table(state)
    # Older callers may still be in flight across a hot code upgrade. Their
    # generation is conservatively fenced by every namespace invalidation.
    {:reply, Map.get(state, :legacy_generation, state.generation), state}
  end

  def handle_call({:generation, namespace}, _from, state) do
    state = ensure_state_table(state)
    {:reply, generation_for_namespace(state, namespace), state}
  end

  def handle_call({:store_if_current, key, value, generation}, _from, state) do
    state = ensure_state_table(state)
    if current_generation?(state, key, generation), do: insert_unsafe(state.order, key, value)
    {:reply, :ok, state}
  end

  def handle_call(:clear, _from, state) do
    state = ensure_state_table(state)
    :ets.delete_all_objects(@table)
    :ets.delete_all_objects(state.order)
    {:reply, :ok, new_generation_state(state)}
  end

  def handle_call({:delete_namespaces, namespaces}, _from, state) do
    state = ensure_state_table(state)
    delete_namespaces_unsafe(state.order, namespaces)
    versions = Map.get(state, :namespace_generations, %{})
    versions = Enum.reduce(namespaces, versions, &Map.put(&2, &1, make_ref()))

    state =
      if map_size(versions) > @max_namespace_generations do
        # Bound state even if many distinct namespaces are supplied. A rare
        # full-generation reset is safe, though it rejects unrelated fills.
        new_generation_state(state)
      else
        state
        |> Map.put(:namespace_generations, versions)
        |> Map.put(:legacy_generation, make_ref())
      end

    {:reply, :ok, state}
  end

  @impl true
  def handle_cast({:expire, stamp}, state) do
    evict(state.order, stamp)
    {:noreply, state}
  end

  defp fetch_or_store(key, fun, attempts_left) when attempts_left > 0 do
    ensure_table()

    case lookup_fresh(key) do
      {:ok, {:hit, value}} -> {value, nil}
      {:ok, :miss} -> store_computed(key, fun, attempts_left)
      :retry -> fetch_or_store(key, fun, attempts_left - 1)
    end
  end

  defp fetch_or_store(key, fun, _attempts_left) do
    ensure_table()

    case lookup_fresh_unsafe(key) do
      {:hit, value} ->
        {value, nil}

      :miss ->
        store_computed(key, fun, 0)
    end
  end

  defp store_computed(key, fun, attempts_left) do
    generation = owner_call({:generation, key_namespace(key)}, attempts_left)
    {value, _} = result = fun.()
    :ok = owner_call({:store_if_current, key, value, generation}, attempts_left)
    result
  end

  defp lookup_fresh(key) do
    {:ok, lookup_fresh_unsafe(key)}
  rescue
    error in ArgumentError -> handle_stale_table(error)
  end

  defp lookup_fresh_unsafe(key) do
    case :ets.lookup(@table, key) do
      [{^key, {inserted_at, _} = stamp, value}] ->
        if monotonic_ms() - inserted_at <= ttl_ms() do
          {:hit, value}
        else
          GenServer.cast(__MODULE__, {:expire, stamp})
          :miss
        end

      _other ->
        :miss
    end
  end

  # Only the owner writes either table. A unique sequence breaks ties
  # between inserts in the same millisecond and fences delayed expirations.
  defp new_order, do: :ets.new(:fragment_order, [:private, :ordered_set])

  defp insert_unsafe(order, key, value) do
    case :ets.lookup_element(@table, key, 2, nil) do
      nil -> :ok
      old_stamp -> :ets.delete(order, old_stamp)
    end

    stamp = {monotonic_ms(), System.unique_integer([:monotonic])}
    :ets.insert(@table, {key, stamp, value})
    :ets.insert(order, {stamp, key})
    trim(order, max_entries())
  end

  defp trim(order, maximum) do
    if :ets.info(order, :size) > maximum do
      evict(order, :ets.first(order))
      trim(order, maximum)
    end
  end

  defp evict(order, stamp) do
    case :ets.take(order, stamp) do
      [{^stamp, key}] -> :ets.delete(@table, key)
      [] -> :ok
    end
  end

  defp clear(attempts_left) when attempts_left > 0 do
    ensure_table()
    owner_call(:clear, attempts_left)
  end

  defp clear(_attempts_left) do
    ensure_table()
    owner_call(:clear, 0)
  end

  defp delete_namespaces(namespaces, attempts_left) when attempts_left > 0 do
    ensure_table()
    owner_call({:delete_namespaces, namespaces}, attempts_left)
  end

  defp delete_namespaces(namespaces, _attempts_left) do
    ensure_table()
    owner_call({:delete_namespaces, namespaces}, 0)
  end

  defp delete_namespaces_unsafe(order, namespaces) do
    # Match on the key inside ETS without copying cached thread trees.
    delete_matching = fn table, pattern ->
      clauses =
        for namespace <- namespaces do
          {pattern, [{:"=:=", {:element, 1, :"$1"}, {:const, namespace}}], [true]}
        end

      :ets.select_delete(table, clauses)
    end

    delete_matching.(@table, {:"$1", :_, :_})
    delete_matching.(order, {:_, :"$1"})
    :ok
  end

  defp key_namespace(key) when is_tuple(key) and tuple_size(key) > 0,
    do: {:tuple, elem(key, 0)}

  defp key_namespace(_key), do: :plain

  defp generation_for_namespace(state, namespace) do
    namespace_version =
      case namespace do
        {:tuple, namespace} -> Map.get(Map.get(state, :namespace_generations, %{}), namespace)
        :plain -> nil
      end

    {state.generation, namespace_version}
  end

  defp current_generation?(state, key, generation) when is_tuple(generation),
    do: generation == generation_for_namespace(state, key_namespace(key))

  defp current_generation?(state, _key, generation) when is_reference(generation),
    do: generation == Map.get(state, :legacy_generation, state.generation)

  defp current_generation?(_state, _key, _generation), do: false

  defp new_generation_state(state) do
    state
    |> Map.put(:generation, make_ref())
    |> Map.put(:legacy_generation, make_ref())
    |> Map.put(:namespace_generations, %{})
  end

  defp ensure_table do
    case :ets.whereis(@table) do
      :undefined -> owner_call(:ensure_table, @retry_attempts)
      _table -> :ok
    end
  end

  defp ensure_owner_started do
    case Process.whereis(__MODULE__) do
      nil ->
        case Process.whereis(Eirinchan.Supervisor) do
          supervisor when is_pid(supervisor) ->
            wait_for_supervised_owner(supervisor, @supervisor_wait_attempts)

          nil ->
            case start_link([]) do
              {:ok, _pid} -> :ok
              {:error, {:already_started, _pid}} -> :ok
            end
        end

      _pid ->
        :ok
    end
  end

  defp wait_for_supervised_owner(supervisor, attempts_left) do
    case Process.whereis(__MODULE__) do
      pid when is_pid(pid) ->
        :ok

      nil when attempts_left > 0 ->
        if Process.alive?(supervisor) do
          Process.sleep(@supervisor_wait_ms)
          wait_for_supervised_owner(supervisor, attempts_left - 1)
        else
          exit(:cache_supervisor_unavailable)
        end

      nil ->
        exit(:cache_owner_unavailable)
    end
  end

  # Discard old-format cache entries on an in-place upgrade.
  defp ensure_state_table(state) when not is_map_key(state, :order) do
    table = create_table()
    :ets.delete_all_objects(table)
    new_generation_state(%{table: table, order: new_order()})
  end

  defp ensure_state_table(state) do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.delete_all_objects(state.order)
        state |> Map.put(:table, create_table()) |> new_generation_state()

      _table -> state
    end
  end

  defp owner_call(message, attempts_left) do
    ensure_owner_started()
    GenServer.call(__MODULE__, message)
  catch
    :exit, {reason, {GenServer, :call, _args}} = error when attempts_left > 0 ->
      if retryable_owner_exit?(reason),
        do: owner_call(message, attempts_left - 1),
        else: exit(error)
  end

  defp retryable_owner_exit?(reason) when reason in [:noproc, :normal, :shutdown, :killed],
    do: true

  defp retryable_owner_exit?({:shutdown, _reason}), do: true
  defp retryable_owner_exit?(_reason), do: false

  defp create_table do
    case :ets.whereis(@table) do
      :undefined ->
        :ets.new(@table, [
          :named_table,
          :protected,
          :set,
          read_concurrency: true,
          write_concurrency: true
        ])

      table ->
        table
    end
  end

  defp handle_stale_table(error) do
    if stale_table_error?(error) do
      owner_call(:ensure_table, @retry_attempts)
      :retry
    else
      raise error
    end
  end

  defp cache_config, do: Application.get_env(:eirinchan, :fragment_cache, [])
  defp max_entries, do: max(Keyword.get(cache_config(), :max_entries, @default_max_entries), 1)
  defp ttl_ms, do: max(Keyword.get(cache_config(), :ttl_ms, @default_ttl_ms), 1)
  defp monotonic_ms, do: System.monotonic_time(:millisecond)

  defp stale_table_error?(%ArgumentError{message: message}) when is_binary(message) do
    String.contains?(message, "ETS table") or
      String.contains?(message, "table identifier does not refer to an existing ETS table")
  end

  defp stale_table_error?(_error), do: false
end
