defmodule CausalCrdtTest do
  use ExUnit.Case, async: true
  doctest DeltaCrdt

  alias DeltaCrdt.AWLWWMap

  describe "with context" do
    setup do
      {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)

      {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)

      {:ok, c3} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)

      DeltaCrdt.set_neighbours(c1, [c1, c2, c3])
      DeltaCrdt.set_neighbours(c2, [c1, c2, c3])
      DeltaCrdt.set_neighbours(c3, [c1, c2, c3])
      [c1: c1, c2: c2, c3: c3]
    end

    test "basic test case", context do
      DeltaCrdt.put(context.c1, "Derek", "Kraan")
      DeltaCrdt.put(context.c1, :Tonci, "Galic")

      assert %{"Derek" => "Kraan", Tonci: "Galic"} == DeltaCrdt.to_map(context.c1)
    end

    test "merge/3", context do
      DeltaCrdt.merge(context.c1, %{"Derek" => "Kraan", "Moose" => "Code"})
      Process.sleep(100)
      assert %{"Derek" => "Kraan", "Moose" => "Code"} == DeltaCrdt.to_map(context.c2)
    end

    test "drop/3", context do
      DeltaCrdt.merge(context.c1, %{
        "Netherlands" => "Amsterdam",
        "Belgium" => "Brussel",
        "Germany" => "Berlin"
      })

      Process.sleep(100)
      DeltaCrdt.drop(context.c2, ["Belgium", "Germany"])
      Process.sleep(100)
      assert %{"Netherlands" => "Amsterdam"} == DeltaCrdt.to_map(context.c1)
    end

    test "conflicting updates resolve", context do
      DeltaCrdt.put(context.c1, "Derek", "one_wins")
      DeltaCrdt.put(context.c1, "Derek", "two_wins")
      DeltaCrdt.put(context.c1, "Derek", "three_wins")
      Process.sleep(100)
      assert %{"Derek" => "three_wins"} == DeltaCrdt.to_map(context.c1)
      assert %{"Derek" => "three_wins"} == DeltaCrdt.to_map(context.c2)
      assert %{"Derek" => "three_wins"} == DeltaCrdt.to_map(context.c3)
    end

    test "add wins", context do
      DeltaCrdt.put(context.c1, "Derek", "add_wins")
      DeltaCrdt.delete(context.c2, "Derek")
      Process.sleep(100)
      assert %{"Derek" => "add_wins"} == DeltaCrdt.to_map(context.c1)
      assert %{"Derek" => "add_wins"} == DeltaCrdt.to_map(context.c2)
    end

    test "can remove", context do
      DeltaCrdt.put(context.c1, "Derek", "add_wins")
      Process.sleep(100)
      assert %{"Derek" => "add_wins"} == DeltaCrdt.to_map(context.c2)
      DeltaCrdt.delete(context.c1, "Derek")
      Process.sleep(100)
      assert %{} == DeltaCrdt.to_map(context.c1)
      assert %{} == DeltaCrdt.to_map(context.c2)
    end
  end

  describe "with a max_sync_size smaller than the difference" do
    setup do
      {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 20, max_sync_size: 10)
      {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 20, max_sync_size: 10)
      [c1: c1, c2: c2]
    end

    test "syncing to an empty neighbour does not lose data", context do
      data = Map.new(1..100, fn i -> {i, i} end)
      DeltaCrdt.merge(context.c1, data)

      DeltaCrdt.set_neighbours(context.c1, [context.c2])
      DeltaCrdt.set_neighbours(context.c2, [context.c1])
      Process.sleep(1_000)

      assert data == DeltaCrdt.to_map(context.c1)
      assert data == DeltaCrdt.to_map(context.c2)
    end

    test "both neighbours keep their data", context do
      data1 = Map.new(1..50, fn i -> {{:c1, i}, i} end)
      data2 = Map.new(1..50, fn i -> {{:c2, i}, i} end)
      DeltaCrdt.merge(context.c1, data1)
      DeltaCrdt.merge(context.c2, data2)

      DeltaCrdt.set_neighbours(context.c1, [context.c2])
      DeltaCrdt.set_neighbours(context.c2, [context.c1])
      Process.sleep(1_000)

      assert Map.merge(data1, data2) == DeltaCrdt.to_map(context.c1)
      assert Map.merge(data1, data2) == DeltaCrdt.to_map(context.c2)
    end

    test "removals still propagate", context do
      DeltaCrdt.set_neighbours(context.c1, [context.c2])
      DeltaCrdt.set_neighbours(context.c2, [context.c1])

      DeltaCrdt.merge(context.c1, Map.new(1..100, fn i -> {i, i} end))
      Process.sleep(1_000)
      assert 100 == map_size(DeltaCrdt.to_map(context.c2))

      DeltaCrdt.drop(context.c1, Enum.to_list(1..50))
      Process.sleep(1_000)

      expected = Map.new(51..100, fn i -> {i, i} end)
      assert expected == DeltaCrdt.to_map(context.c1)
      assert expected == DeltaCrdt.to_map(context.c2)
    end

    test "accepts a diff from a replica on the previous version" do
      {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50, max_sync_size: 1)
      DeltaCrdt.merge(c1, Map.new(1..100, &{&1, &1}))

      {:continue, continuation} =
        MerkleMap.new() |> MerkleMap.update_hashes() |> MerkleMap.prepare_partial_diff(8)

      # the previous version's Diff has no `cloud` or `truncated` fields
      old_diff =
        %DeltaCrdt.CausalCrdt.Diff{
          continuation: continuation,
          dots: %{},
          from: self(),
          to: c1,
          originator: self()
        }
        |> Map.drop([:cloud, :truncated])

      send(c1, {:diff, old_diff})

      assert_receive {tag, _diff} when tag in [:diff, :ack_diff]
      assert Process.alive?(c1)
    end
  end

  test "synchronization is directional, diffs are sent TO neighbours" do
    {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)
    {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)
    DeltaCrdt.set_neighbours(c1, [c2])
    DeltaCrdt.put(c1, "Derek", "Kraan")
    DeltaCrdt.put(c2, "Tonci", "Galic")
    Process.sleep(100)
    assert %{"Derek" => "Kraan"} == DeltaCrdt.to_map(c1)
    assert %{"Derek" => "Kraan", "Tonci" => "Galic"} == DeltaCrdt.to_map(c2)
  end

  test "can sync to neighbours specified by name" do
    {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50, name: :neighbour_name_1)
    {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50, name: :neighbour_name_2)
    DeltaCrdt.set_neighbours(c1, [:neighbour_name_2])
    DeltaCrdt.set_neighbours(c2, [{:neighbour_name_1, node()}])
    DeltaCrdt.put(c1, "Derek", "Kraan")
    DeltaCrdt.put(c2, "Tonci", "Galic")
    Process.sleep(100)
    assert %{"Derek" => "Kraan", "Tonci" => "Galic"} = DeltaCrdt.to_map(c1)
    assert %{"Derek" => "Kraan", "Tonci" => "Galic"} = DeltaCrdt.to_map(c2)
  end

  test "storage backend can store and retrieve state" do
    DeltaCrdt.start_link(AWLWWMap, storage_module: MemoryStorage, name: :storage_test)

    DeltaCrdt.put(:storage_test, "Derek", "Kraan")
    assert %{"Derek" => "Kraan"} = DeltaCrdt.to_map(:storage_test)
  end

  test "storage backend is used to rehydrate state after a crash" do
    task =
      Task.async(fn ->
        DeltaCrdt.start_link(AWLWWMap, storage_module: MemoryStorage, name: :storage_test)
        DeltaCrdt.put(:storage_test, "Derek", "Kraan")
      end)

    Task.await(task)

    # time for the previous process to deregister itself
    Process.sleep(10)

    {:ok, _} = DeltaCrdt.start_link(AWLWWMap, storage_module: MemoryStorage, name: :storage_test)

    assert %{"Derek" => "Kraan"} = DeltaCrdt.to_map(:storage_test)
  end

  test "syncs after adding neighbour" do
    {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)
    {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)
    DeltaCrdt.put(c1, "CRDT1", "represent")
    DeltaCrdt.put(c2, "CRDT2", "also here")
    DeltaCrdt.set_neighbours(c1, [c2])
    Process.sleep(100)
    assert %{} = DeltaCrdt.to_map(c1)
  end

  test "can sync after network partition" do
    {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)

    {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 50)

    DeltaCrdt.set_neighbours(c1, [c2])
    DeltaCrdt.set_neighbours(c2, [c1])

    DeltaCrdt.put(c1, "CRDT1", "represent")

    DeltaCrdt.put(c2, "CRDT2", "also here")

    Process.sleep(200)
    assert %{"CRDT1" => "represent", "CRDT2" => "also here"} = DeltaCrdt.to_map(c1)

    # uncouple them
    DeltaCrdt.set_neighbours(c1, [])
    DeltaCrdt.set_neighbours(c2, [])

    DeltaCrdt.put(c1, "CRDTa", "only present in 1")
    DeltaCrdt.put(c1, "CRDTb", "only present in 1")
    DeltaCrdt.delete(c1, "CRDT1")

    Process.sleep(200)

    assert Map.has_key?(DeltaCrdt.to_map(c1), "CRDTa")
    refute Map.has_key?(DeltaCrdt.to_map(c2), "CRDTa")

    # make them neighbours again
    DeltaCrdt.set_neighbours(c1, [c2])
    DeltaCrdt.set_neighbours(c2, [c1])

    Process.sleep(200)

    assert Map.has_key?(DeltaCrdt.to_map(c1), "CRDTa")
    refute Map.has_key?(DeltaCrdt.to_map(c1), "CRDT1")
    assert Map.has_key?(DeltaCrdt.to_map(c2), "CRDTa")
    refute Map.has_key?(DeltaCrdt.to_map(c2), "CRDT1")
  end

  test "syncing when values happen to be the same" do
    {:ok, c1} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 20)
    {:ok, c2} = DeltaCrdt.start_link(AWLWWMap, sync_interval: 20)
    DeltaCrdt.set_neighbours(c1, [c2])
    DeltaCrdt.set_neighbours(c2, [c1])

    DeltaCrdt.put(c1, "key", "value")
    DeltaCrdt.put(c2, "key", "value")

    Process.sleep(50)

    DeltaCrdt.delete(c1, "key")

    Process.sleep(50)

    refute Map.has_key?(DeltaCrdt.to_map(c1), "key")
    refute Map.has_key?(DeltaCrdt.to_map(c2), "key")
  end

  test "can read a single key" do
    {:ok, c} = DeltaCrdt.start_link(AWLWWMap)

    DeltaCrdt.put(c, "key1", "value1")
    DeltaCrdt.put(c, "key2", "value2")

    assert %{"key1" => "value1"} == DeltaCrdt.read(c, ~w[key1])
    assert "value1" == DeltaCrdt.get(c, "key1")
  end

  test "can read multiple keys" do
    {:ok, c} = DeltaCrdt.start_link(AWLWWMap)

    DeltaCrdt.put(c, "key1", "value1")
    DeltaCrdt.put(c, "key2", "value2")
    DeltaCrdt.put(c, "key3", "value3")

    assert %{"key1" => "value1", "key3" => "value3"} == DeltaCrdt.read(c, ~w[key1 key3])
    assert %{"key1" => "value1", "key3" => "value3"} == DeltaCrdt.take(c, ~w[key1 key3])
  end
end
