defmodule Mutex.Test.Utils do
  require Logger

  def rand_mod do
    :"Elixir.Test_Mutex_#{:erlang.unique_integer([:positive])}"
  end

  def awack(timeout \\ 5000) do
    {ack, wack} = vawack(timeout)
    {fn -> ack.(:ok) end, wack}
  end

  def vawack(timeout \\ 5000) do
    this = self()
    ref = make_ref()

    ack = fn value ->
      send(this, {ref, value})
    end

    wack = fn ->
      receive do
        {^ref, value} -> value
      after
        timeout -> exit(:timeout)
      end
    end

    {ack, wack}
  end

  # synchronizes several processes on a label, that is, when a participant
  # process calls the returned fun with a label, they'll block until all other
  # participants called the same label.
  def syncher(n_procs) when n_procs >= 2 do
    parent = self()
    n_clients = n_procs - 1
    ref = make_ref()

    fn key ->
      case self() do
        ^parent ->
          syncher_parent_loop(n_clients, key, ref, %{})

        from_pid ->
          send(parent, {:ack, ref, key, from_pid})

          receive do
            {:continue, ^ref, ^key} -> :ok
          after
            5000 -> exit(:timeout)
          end
      end
    end
  end

  defp syncher_parent_loop(n_clients, key, ref, others) when map_size(others) == n_clients do
    others |> Map.keys() |> Enum.each(&send(&1, {:continue, ref, key}))
  end

  defp syncher_parent_loop(n_clients, key, ref, others) do
    receive do
      {:ack, ^ref, ^key, from_pid} ->
        syncher_parent_loop(n_clients, key, ref, Map.put(others, from_pid, true))
    after
      5000 -> exit(:timeout)
    end
  end

  def spawn_hang(link? \\ true, fun) do
    executor = fn ->
      fun.()
      hang()
    end

    if link? do
      xspawn(executor)
    else
      spawn(executor)
    end
  end

  def hang do
    receive do
      :this_should_never_be_sent -> Logger.debug("Hanging stops")
    end
  end

  def kill_after(pid, sleep) do
    Process.sleep(sleep)
    kill(pid)
  end

  def kill(pid) do
    Process.unlink(pid)
    Process.exit(pid, :kill)
  end

  # Spawns a process linked to the caller like spawn_link. The process is killed
  # at the end of the test.
  def xspawn(fun) do
    pid = spawn_link(fun)
    ExUnit.Callbacks.on_exit(fn -> kill(pid) end)
    pid
  end

  def await_down(pid) when is_pid(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, reason} -> reason
    after
      5000 -> ExUnit.Assertions.flunk("process #{inspect(pid)} did not exit")
    end
  end

  # Blocks until the given pid is registered in the mutex as a waiter for the
  # given key. This lets tests order waiter registrations deterministically
  # before triggering a release or a kill.
  def wait_for_waiting_pid(mutex, key, pid, attempts \\ 50)

  def wait_for_waiting_pid(mutex, key, pid, 0) do
    %{waiters: waiters} = :sys.get_state(mutex)
    registered = Map.get(waiters, key, nil)

    ExUnit.Assertions.flunk(
      "process #{inspect(pid)} was not registered as a waiter for key #{inspect(key)}, waiters: #{inspect(registered)}"
    )
  end

  def wait_for_waiting_pid(mutex, key, pid, attempts) do
    if waiter_registered?(mutex, key, pid) do
      :ok
    else
      Process.sleep(10)
      wait_for_waiting_pid(mutex, key, pid, attempts - 1)
    end
  end

  # Reads the server internal state. Single place to update when the waiters
  # representation changes.
  defp waiter_registered?(mutex, key, pid) do
    %{waiters: waiters} = :sys.get_state(mutex)

    waiters
    |> Map.get(key, :queue.new())
    |> :queue.to_list()
    |> Enum.any?(fn {{waiter_pid, _tag}, _wait_ref} -> waiter_pid == pid end)
  end

  # Blocks until the given pid waits in the mutex: it is blocked in a call of
  # the library and stays blocked after the mutex handled all the messages sent
  # before. Unlike `wait_for_waiting_pid/4` it only observes the waiting
  # process, never the mutex state, so it also works while the mutex is
  # suspended. The key is only used in the failure message. The waiter must
  # reach that point without calling the mutex for another key in between, or
  # after a call that the mutex answers.
  def wait_for_blocked_pid(mutex, key, pid, attempts \\ 50)

  def wait_for_blocked_pid(_mutex, key, pid, 0) do
    ExUnit.Assertions.flunk("process #{inspect(pid)} was not waiting for key #{inspect(key)}")
  end

  def wait_for_blocked_pid(mutex, key, pid, attempts) do
    if blocked_in_library_call?(pid) and blocked_across_barrier?(mutex, pid) do
      :ok
    else
      Process.sleep(10)
      wait_for_blocked_pid(mutex, key, pid, attempts - 1)
    end
  end

  # Reading the stacktrace runs a signal in the target process, which costs it
  # reductions. It must be read before taking a snapshot.
  defp blocked_in_library_call?(pid) do
    case Process.info(pid, :current_stacktrace) do
      {:current_stacktrace, stack} -> Enum.any?(stack, fn {mod, _, _, _} -> library_module?(mod) end)
      nil -> false
    end
  end

  defp library_module?(mod) do
    {:ok, modules} = :application.get_key(:mutex, :modules)
    mod in [GenServer, :gen] or (mod in modules and mod != __MODULE__)
  end

  defp blocked_across_barrier?(mutex, pid) do
    before = blocked_snapshot(pid)
    _ = :sys.get_state(mutex)
    match?([status: :waiting, reductions: _, message_queue_len: 0], before) and blocked_snapshot(pid) == before
  end

  # Status, reductions and mailbox length of a process. Reading them does not
  # change them: two equal snapshots tell the process did not run in between.
  def blocked_snapshot(pid) do
    Process.info(pid, [:status, :reductions, :message_queue_len])
  end

  # Records the messages received by the process from now on, until
  # `received_messages/1` is called.
  def trace_messages(pid) do
    1 = :erlang.trace(pid, true, [:receive])
    :ok
  end

  # Stops recording the messages received by the process, and returns them.
  def received_messages(pid) do
    1 = :erlang.trace(pid, false, [:receive])
    ref = :erlang.trace_delivered(pid)

    receive do
      {:trace_delivered, ^pid, ^ref} -> collect_traced_messages(pid, [])
    after
      5000 -> exit(:timeout)
    end
  end

  defp collect_traced_messages(pid, acc) do
    receive do
      {:trace, ^pid, :receive, msg} -> collect_traced_messages(pid, [msg | acc])
    after
      0 -> :lists.reverse(acc)
    end
  end

  @doc """
  Ensures that the exception message can be generated
  """
  def ensure_message(e) do
    if Exception.message(e) =~ "failed to produce a message with" do
      ExUnit.Assertions.flunk("Exception cannot produce a message: #{inspect(e)}")
    end
  end
end
