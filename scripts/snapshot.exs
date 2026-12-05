# What a running node looks like, one line per thing, for comparing the node
# that was hot-upgraded with a node that booted the new release from scratch.
#
# Evaluated on the node through `bin/<release> rpc`, so it is plain Elixir with
# no module definition, and it must not raise: a line is printed for what could
# be read, and what could not is left out.
#
# Every line is "RELUP_GUARD_SNAPSHOT: <kind>\t<item>". Anything whose printed
# form holds a pid, a reference, a port or a function is left out, since those
# differ between any two nodes. That includes a name built from a pid, such as
# the table :"my_table_<0.512.0>".

unstable? = fn text ->
  String.contains?(text, ["#PID<", "#Reference<", "#Port<", "#Function<"]) or
    Regex.match?(~r/<\d+\.\d+\.\d+>/, text)
end

show = fn term -> inspect(term, limit: :infinity, printable_limit: :infinity) end

emit = fn kind, text ->
  if not unstable?.(text), do: IO.puts("RELUP_GUARD_SNAPSHOT: #{kind}\t#{text}")
end

safely = fn fun ->
  try do
    fun.()
  rescue
    _ -> nil
  catch
    _, _ -> nil
  end
end

# Applications that are started, with their version.
for {app, _description, vsn} <- Application.started_applications() do
  emit.("application", "#{app} #{vsn}")
end

# The supervision tree of every application: each child that has an id of its
# own, by its path from the application. Children started on demand, of a
# DynamicSupervisor for instance, have no id and are left out.
children_of = fn supervisor ->
  safely.(fn -> GenServer.call(supervisor, :which_children, 5_000) end) || []
end

walk = fn walk, supervisor, path, depth ->
  for {id, child, type, _modules} <- children_of.(supervisor), id != :undefined do
    name = show.(id)

    if not unstable?.(name) do
      here = path <> " > " <> name
      state = if is_pid(child), do: "running", else: "not running"
      emit.("supervised", "#{here} (#{type}, #{state})")

      if type == :supervisor and is_pid(child) and depth < 10 do
        walk.(walk, child, here, depth + 1)
      end
    end
  end
end

for {app, _description, _vsn} <- Application.started_applications() do
  safely.(fn ->
    case :application_controller.get_master(app) do
      master when is_pid(master) ->
        case :application_master.get_child(master) do
          {top, _module} when is_pid(top) -> walk.(walk, top, Atom.to_string(app), 1)
          _ -> nil
        end

      _ ->
        nil
    end
  end)
end

# Telemetry handlers, when the release has telemetry.
if Code.ensure_loaded?(:telemetry) and function_exported?(:telemetry, :list_handlers, 1) do
  safely.(fn ->
    for handler <- :telemetry.list_handlers([]) do
      emit.("telemetry handler", "#{show.(handler.id)} on #{show.(handler.event_name)}")
    end
  end)
end

# Logger handlers and primary filters.
safely.(fn ->
  for id <- :logger.get_handler_ids(), do: emit.("logger handler", show.(id))

  for {id, _filter} <- Map.get(:logger.get_primary_config(), :filters, []) do
    emit.("logger filter", show.(id))
  end
end)

# Named ETS tables and registered processes.
for table <- :ets.all(), is_atom(table), do: emit.("ets table", show.(table))
for name <- Process.registered(), do: emit.("registered process", show.(name))

# persistent_term entries: the key, and for a map the keys it holds, which is
# where a cache filled by the previous version shows its old shape.
safely.(fn ->
  for {key, value} <- :persistent_term.get() do
    shape =
      cond do
        is_struct(value) -> "a #{show.(value.__struct__)} struct"
        is_map(value) and map_size(value) <= 50 and Enum.all?(Map.keys(value), &is_atom/1) ->
          "a map with keys #{show.(value |> Map.keys() |> Enum.sort())}"

        is_map(value) -> "a map"
        true -> "a value"
      end

    emit.("persistent_term", "#{show.(key)} holding #{shape}")
  end
end)

IO.puts("RELUP_GUARD_SNAPSHOT_DONE")
