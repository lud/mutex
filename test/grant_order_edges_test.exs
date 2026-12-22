defmodule Mutex.GrantOrderEdgesTest do
  alias Mutex.Lock
  alias Mutex.LockError
  import Mutex.Test.Utils
  use ExUnit.Case, async: true

  @moduletag :capture_log
  @moduletag timeout: 5000
  @mut rand_mod()

  setup do
    {:ok, _pid} = start_supervised({Mutex, name: @mut})
    :ok
  end

  describe "await/3 on a key locked by another process" do
    test "the timeout expires before its turn: exits with {:timeout, _}, its mailbox holds no message from the mutex, then or later" do
      lock = Mutex.lock!(@mut, :k)

      {waiter, wack} = join_line(:k, fn -> catch_exit(Mutex.await(@mut, :k, 100)) end)

      assert {:timeout, _} = wack.()
      sync_mutex()
      assert {:messages, []} = Process.info(waiter, :messages)

      :ok = Mutex.release(@mut, lock)
      sync_mutex()
      assert {:messages, []} = Process.info(waiter, :messages)
    end

    test "the timeout expires as the key is handed to it, waiter B behind it: await returns the lock, or exits with {:timeout, _}, B owns the key, no message" do
      lock = Mutex.lock!(@mut, :k)
      {a, wack_a} = join_line(:k, fn -> try_await(:k, 200) end)
      a_in_line = blocked_snapshot(a)
      {b, wack_b} = join_line(:k)

      hand_over_past_timeout(a, a_in_line, lock)

      case wack_a.() do
        {:ok, %Lock{key: :k}} ->
          assert_owner(:k, a)

        {:exit, {:timeout, _}} ->
          assert %Lock{key: :k} = wack_b.()
          assert_owner(:k, b)
          sync_mutex()
          assert {:messages, []} = Process.info(a, :messages)
      end
    end

    test "the caller owns another key K1, gives up, then dies: K1 stays owned by the caller while it lives, then goes to the first waiter of its line" do
      _lock = Mutex.lock!(@mut, :k)
      caller = spawn_actor()
      %Lock{} = run(caller, fn -> Mutex.lock!(@mut, :k1) end)
      {w1, wack_w1} = join_line(:k1)
      {w2, _wack_w2} = join_line(:k1)
      trace_messages(w1)
      trace_messages(w2)

      assert {:timeout, _} = run(caller, fn -> catch_exit(Mutex.await(@mut, :k, 100)) end)
      sync_mutex()
      assert_owner(:k1, caller)
      assert_still_waiting([w1])

      kill(caller)

      assert %Lock{key: :k1} = wack_w1.()
      assert_owner(:k1, w1)
      await_down(caller)
      sync_mutex()
      assert_still_waiting([w2])
    end

    test "the caller owns the key itself and its call times out before the mutex answers, with B in line: the caller still owns the key, B keeps waiting, no message" do
      caller = spawn_actor()
      %Lock{} = run(caller, fn -> Mutex.lock!(@mut, :k) end)
      {b, _wack_b} = join_line(:k)
      trace_messages(b)

      :ok = :sys.suspend(@mut)
      wack_caller = run_async(caller, fn -> try_await(:k, 100) end)
      wait_for_blocked_pid(@mut, :k, caller)
      wait_woken_or_past_timeout(caller, blocked_snapshot(caller), 100)
      :ok = :sys.resume(@mut)

      assert {kind, _} = wack_caller.()
      assert kind in [:exit, :error]
      sync_mutex()

      assert_owner(:k, caller)
      assert_still_waiting([b])
    end

    test "the caller gave up before and awaits again: it takes the last place in the line, and gets the key at its turn" do
      lock = Mutex.lock!(@mut, :k)
      {a, wack_a_first} = join_line(:k, fn -> catch_exit(Mutex.await(@mut, :k, 300)) end)
      {b, wack_b} = join_line(:k)

      assert {:timeout, _} = wack_a_first.()
      wack_a = run_async(a, fn -> Mutex.await(@mut, :k, :infinity) end)
      wait_for_blocked_pid(@mut, :k, a)

      :ok = Mutex.release(@mut, lock)
      assert_owner(:k, b)
      assert %Lock{key: :k} = lock_b = wack_b.()

      :ok = run(b, fn -> Mutex.release(@mut, lock_b) end)
      assert_owner(:k, a)
      assert %Lock{key: :k} = wack_a.()
    end
  end

  describe "release/2 of a key with waiters A, B, C in line, in that order" do
    test "release returns with the key owned by A, A waits with a finite timeout: its await returns a lock for the key" do
      %{lock: lock, a: a, wack_a: wack_a} = line_abc(:k, fn -> Mutex.await(@mut, :k, 1000) end)

      assert :ok = Mutex.release(@mut, lock)
      assert_owner(:k, a)

      assert %Lock{type: :single, key: :k} = wack_a.()
    end

    test "release returns with the key owned by A, A waits with :infinity: its await returns a lock for the key" do
      %{lock: lock, a: a, wack_a: wack_a} = line_abc(:k, fn -> Mutex.await(@mut, :k, :infinity) end)

      assert :ok = Mutex.release(@mut, lock)
      assert_owner(:k, a)

      assert %Lock{type: :single, key: :k} = wack_a.()
    end

    test "release returns with the key owned by A, A waits in await_all/2 on its first key: it locks the next ones, gets a lock for all its keys" do
      %{lock: lock, a: a, wack_a: wack_a} = line_abc(:k, fn -> Mutex.await_all(@mut, [:k_next, :k]) end)

      assert :ok = Mutex.release(@mut, lock)
      assert_owner(:k, a)

      assert %Lock{type: :multi, keys: [:k, :k_next]} = wack_a.()
      assert_owner(:k_next, a)
    end

    test "B and C stay blocked in await, and receive no message from the mutex" do
      %{lock: lock, wack_a: wack_a, b: b, c: c} = line_abc(:k)
      trace_messages(b)
      trace_messages(c)

      :ok = Mutex.release(@mut, lock)
      assert %Lock{key: :k} = wack_a.()
      sync_mutex()

      assert_still_waiting([b, c])
    end

    test "A, handed the key, dies while owning it: the key goes to B" do
      %{lock: lock, a: a, wack_a: wack_a, b: b, wack_b: wack_b, c: c} = line_abc(:k)
      trace_messages(c)

      :ok = Mutex.release(@mut, lock)
      assert %Lock{key: :k} = wack_a.()
      kill(a)

      assert %Lock{key: :k} = wack_b.()
      assert_owner(:k, b)
      await_down(a)
      sync_mutex()
      assert_still_waiting([c])
    end

    test "A died while waiting, A and B died, the mutex saw their deaths before the release: release returns with the key already owned by C" do
      %{lock: lock, a: a, b: b, c: c, wack_c: wack_c} = line_abc(:k)
      kill(a)
      kill(b)
      await_down(a)
      await_down(b)
      sync_mutex()

      :ok = Mutex.release(@mut, lock)
      assert_owner(:k, c)

      assert %Lock{key: :k} = wack_c.()
    end

    test "A died while waiting, the release reaches the mutex before A's death does: the key ends up owned by B" do
      %{lock: lock, a: a, b: b, wack_b: wack_b} = line_abc(:k)

      :ok = :sys.suspend(@mut)
      :ok = Mutex.release_async(@mut, lock)
      kill(a)
      await_down(a)
      :ok = :sys.resume(@mut)

      assert %Lock{key: :k} = wack_b.()
      assert_owner(:k, b)
    end

    test "every waiter of the line gave up or died (several of them died): right after release returns, the key is free" do
      lock = Mutex.lock!(@mut, :k)
      {a, _wack_a} = join_line(:k)
      {_b, wack_b} = join_line(:k, fn -> catch_exit(Mutex.await(@mut, :k, 100)) end)
      {c, _wack_c} = join_line(:k)
      other = spawn_actor()

      kill(a)
      kill(c)
      await_down(a)
      await_down(c)
      assert {:timeout, _} = wack_b.()
      sync_mutex()

      :ok = Mutex.release(@mut, lock)
      assert {:ok, %Lock{key: :k}} = run(other, fn -> Mutex.lock(@mut, :k) end)
    end

    test "a process waits on another key: it keeps waiting, the other key stays with its owner" do
      %{lock: lock, wack_a: wack_a} = line_abc(:k)
      owner = spawn_actor()
      %Lock{} = run(owner, fn -> Mutex.lock!(@mut, :other) end)
      {d, _wack_d} = join_line(:other)
      trace_messages(d)

      :ok = Mutex.release(@mut, lock)
      assert %Lock{key: :k} = wack_a.()
      sync_mutex()

      assert [] = received_messages(d)
      assert {:status, :waiting} = Process.info(d, :status)
      assert_owner(:other, owner)
    end
  end

  describe "the other ways a key is freed hand it to the first waiter of its line" do
    test "release_async/2" do
      lock = Mutex.lock!(@mut, :k)
      {a, wack_a} = join_line(:k)
      {b, _wack_b} = join_line(:k)
      trace_messages(b)

      :ok = Mutex.release_async(@mut, lock)

      assert %Lock{key: :k} = wack_a.()
      assert_owner(:k, a)
      sync_mutex()
      assert_still_waiting([b])
    end

    test "goodbye/1 from the owner of several keys, each with a line: each key goes to the first waiter of its line" do
      owner = spawn_actor()
      %Lock{} = run(owner, fn -> Mutex.lock!(@mut, :k1) end)
      %Lock{} = run(owner, fn -> Mutex.lock!(@mut, :k2) end)
      {a1, wack_a1} = join_line(:k1)
      {b1, _wack_b1} = join_line(:k1)
      {a2, wack_a2} = join_line(:k2)
      {b2, _wack_b2} = join_line(:k2)
      trace_messages(b1)
      trace_messages(b2)

      :ok = run(owner, fn -> Mutex.goodbye(@mut) end)

      assert %Lock{key: :k1} = wack_a1.()
      assert %Lock{key: :k2} = wack_a2.()
      assert_owner(:k1, a1)
      assert_owner(:k2, a2)
      sync_mutex()
      assert_still_waiting([b1, b2])
    end

    test "the owner of several keys, each with a line, dies: each key goes to the first waiter of its line" do
      owner = spawn_actor()
      %Lock{} = run(owner, fn -> Mutex.lock!(@mut, :k1) end)
      %Lock{} = run(owner, fn -> Mutex.lock!(@mut, :k2) end)
      {a1, wack_a1} = join_line(:k1)
      {b1, _wack_b1} = join_line(:k1)
      {a2, wack_a2} = join_line(:k2)
      {b2, _wack_b2} = join_line(:k2)
      trace_messages(b1)
      trace_messages(b2)

      kill(owner)

      assert %Lock{key: :k1} = wack_a1.()
      assert %Lock{key: :k2} = wack_a2.()
      assert_owner(:k1, a1)
      assert_owner(:k2, a2)
      await_down(owner)
      sync_mutex()
      assert_still_waiting([b1, b2])
    end

    test "release/2 of a multi-key lock, several keys with a line: each key goes to the first waiter of its line" do
      owner = spawn_actor()
      multi_lock = run(owner, fn -> Mutex.await_all(@mut, [:k1, :k2]) end)
      {a1, wack_a1} = join_line(:k1)
      {b1, _wack_b1} = join_line(:k1)
      {a2, wack_a2} = join_line(:k2)
      {b2, _wack_b2} = join_line(:k2)
      trace_messages(b1)
      trace_messages(b2)

      :ok = run(owner, fn -> Mutex.release(@mut, multi_lock) end)

      assert_owner(:k1, a1)
      assert_owner(:k2, a2)
      assert %Lock{key: :k1} = wack_a1.()
      assert %Lock{key: :k2} = wack_a2.()
      sync_mutex()
      assert_still_waiting([b1, b2])
    end

    test "give_away/4 to a process waiting in the line of the key: its await raises :self_deadlock, it owns the key, the others keep waiting in order" do
      lock = Mutex.lock!(@mut, :k)
      {a, wack_a} = join_line(:k)

      {heir, wack_heir} =
        join_line(:k, fn ->
          try do
            Mutex.await(@mut, :k, :infinity)
          rescue
            e in LockError -> {:raised, e}
          end
        end)

      {b, _wack_b} = join_line(:k)
      trace_messages(a)
      trace_messages(b)

      :ok = Mutex.give_away(@mut, lock, heir)

      assert {:raised, %LockError{key: :k, cause: :self_deadlock}} = wack_heir.()
      assert_owner(:k, heir)
      sync_mutex()
      assert_still_waiting([a, b])
      trace_messages(b)

      :ok =
        run(heir, fn ->
          receive do
            {:"MUTEX-TRANSFER", _, heir_lock, _} -> Mutex.release(@mut, heir_lock)
          end
        end)

      assert_owner(:k, a)
      assert %Lock{key: :k} = wack_a.()
      sync_mutex()
      assert_still_waiting([b])
    end

    test "give_away/4 to a dead process: the key goes to the first waiter" do
      {dead, mref} = spawn_monitor(fn -> :ok end)
      assert_receive {:DOWN, ^mref, :process, ^dead, :normal}
      lock = Mutex.lock!(@mut, :k)
      {a, wack_a} = join_line(:k)
      {b, _wack_b} = join_line(:k)
      trace_messages(b)

      :ok = Mutex.give_away(@mut, lock, dead)

      assert %Lock{key: :k} = wack_a.()
      assert_owner(:k, a)
      sync_mutex()
      assert_still_waiting([b])
    end
  end

  describe "a process in line for a key dies while owning other keys" do
    test "each key it owned goes to the first waiter of its line, the key it waited on goes to the waiter behind it once released" do
      lock = Mutex.lock!(@mut, :k3)
      {p, _wack_p} = join_line(:k3, fn -> Mutex.await_all(@mut, [:k1, :k2, :k3]) end)
      {w, wack_w} = join_line(:k3)
      {a1, wack_a1} = join_line(:k1)
      {b1, _wack_b1} = join_line(:k1)
      {a2, wack_a2} = join_line(:k2)
      {b2, _wack_b2} = join_line(:k2)
      trace_messages(b1)
      trace_messages(b2)

      kill(p)

      assert %Lock{key: :k1} = wack_a1.()
      assert %Lock{key: :k2} = wack_a2.()
      assert_owner(:k1, a1)
      assert_owner(:k2, a2)
      await_down(p)
      sync_mutex()
      assert_still_waiting([b1, b2])

      :ok = Mutex.release(@mut, lock)
      assert_owner(:k3, w)
      assert %Lock{key: :k3} = wack_w.()
    end
  end

  # Locks the key from the test process, then puts A, B and C in its line.
  defp line_abc(key, a_fun \\ nil) do
    lock = Mutex.lock!(@mut, key)
    {a, wack_a} = join_line(key, a_fun)
    {b, wack_b} = join_line(key)
    {c, wack_c} = join_line(key)
    %{lock: lock, a: a, wack_a: wack_a, b: b, wack_b: wack_b, c: c, wack_c: wack_c}
  end

  # Starts a process running the given function, by default an await of the
  # key, and returns once it waits in line. The returned function waits for the
  # result of the function.
  defp join_line(key, fun \\ nil) do
    fun = fun || fn -> Mutex.await(@mut, key, :infinity) end
    pid = spawn_actor()
    wack = run_async(pid, fun)
    wait_for_blocked_pid(@mut, key, pid)
    {pid, wack}
  end

  defp try_await(key, timeout) do
    {:ok, Mutex.await(@mut, key, timeout)}
  catch
    :exit, reason -> {:exit, reason}
    :error, error -> {:error, error}
  end

  # Forces the release to reach the mutex before the waiter gives up: the mutex
  # is suspended while the release is sent and the timeout of the waiter
  # expires. A waiter whose timeout is enforced by the mutex does not wake up
  # while the mutex is suspended, so waking up is not required.
  defp hand_over_past_timeout(waiter, snapshot, lock) do
    :ok = :sys.suspend(@mut)
    :ok = Mutex.release_async(@mut, lock)
    wait_woken_or_past_timeout(waiter, snapshot, 100)
    :ok = :sys.resume(@mut)
  end

  defp wait_woken_or_past_timeout(_waiter, _snapshot, 0) do
    :ok
  end

  defp wait_woken_or_past_timeout(waiter, snapshot, attempts) do
    if blocked_snapshot(waiter) == snapshot do
      Process.sleep(5)
      wait_woken_or_past_timeout(waiter, snapshot, attempts - 1)
    else
      :ok
    end
  end

  defp assert_still_waiting(pids) do
    for pid <- pids do
      assert [] = received_messages(pid)
      assert {:status, :waiting} = Process.info(pid, :status)
    end
  end

  defp assert_owner(key, pid) do
    assert {:error, %LockError{key: ^key, cause: {:locked, ^pid}}} = Mutex.lock(@mut, key)
  end

  defp sync_mutex do
    _ = :sys.get_state(@mut)
    :ok
  end

  # A process running the functions it is sent, one at a time. Between two
  # functions it only receives the functions to run, so any other message stays
  # in its mailbox.
  defp spawn_actor do
    xspawn(&actor_loop/0)
  end

  defp actor_loop do
    receive do
      {:run, fun, reply} ->
        reply.(fun.())
        actor_loop()
    end
  end

  defp run(pid, fun) do
    run_async(pid, fun).()
  end

  defp run_async(pid, fun) do
    {ack, wack} = vawack(1000)
    send(pid, {:run, fun, ack})
    wack
  end
end
