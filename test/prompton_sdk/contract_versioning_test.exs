defmodule PromptOnSDK.ContractVersioningTest do
  use PromptOnSDK.RuntimeCase, async: false

  alias Mix.Tasks.Prompton.Export
  alias PromptOnSDK.{ContractFixtures, PromptDocument, Resolver, Snapshot}

  defp decode!(map) do
    assert {:ok, data, []} = PromptDocument.decode(map)
    data
  end

  defp ok_200(map, etag),
    do: {:ok, %{status: 200, body: Jason.encode!(map), etag: etag, last_modified: nil}}

  # Serves contract N of `support_reply` with the ETag `"cN-<generation>"`.
  defp serve_contracts(generation \\ 1) do
    FakeClient.set(:fetch_prompt, fn "support_reply", _etag, opts ->
      ok_200(ContractFixtures.detail(opts[:contract]), ~s("c#{opts[:contract]}-#{generation}"))
    end)
  end

  defp age(contract) do
    :sys.replace_state(Snapshot, fn state ->
      update_in(state.cache[{"support_reply", contract}], fn cache ->
        %{
          cache
          | last_attempt_ms: cache.last_attempt_ms - 10_001,
            last_success_ms: cache.last_success_ms - 10_001
        }
      end)
    end)
  end

  defp fetched do
    for {:fetch_prompt, _key, etag, opts} <- FakeClient.calls(:fetch_prompt),
        do: {opts[:contract], etag}
  end

  describe "PromptDocument" do
    test "a deployment without contract is contract 1" do
      data = decode!(Fixtures.snapshot())

      assert PromptDocument.deployment(data, "diary_generation").contract == 1
      assert PromptDocument.deployment(data, "diary_generation", 2) == nil
      assert {"diary_generation", 1} in PromptDocument.contract_refs(data)
    end

    test "rejects a contract that is not a positive integer" do
      for bad <- [0, -1, "2", 1.0, nil] do
        detail = put_in(ContractFixtures.detail(1), ["deployment", "contract"], bad)

        assert {:error, {:invalid_prompt_document, message}} = PromptDocument.decode(detail)
        assert message =~ "contract must be a positive integer"
      end
    end

    test "rejects malformed contracts maps" do
      bundle = ContractFixtures.bundle([1, 2])
      entry = bundle["contracts"]["support_reply"]["2"]

      for contracts <- [
            [],
            %{"support_reply" => []},
            %{"support_reply" => %{"0" => entry}},
            %{"support_reply" => %{"02" => entry}},
            %{"support_reply" => %{"3" => entry}},
            %{"support_reply" => %{"2" => Map.delete(entry, "deployment")}},
            %{"support_reply" => %{"2" => put_in(entry, ["deployment", "prompt_version"], 9)}}
          ] do
        assert {:error, {:invalid_prompt_document, _}} =
                 PromptDocument.decode(%{bundle | "contracts" => contracts})
      end
    end

    test "a single prompt response of a later contract populates only that contract" do
      data = decode!(ContractFixtures.detail(2))

      assert PromptDocument.contract_refs(data) == [{"support_reply", 2}]
      assert data.deployments["support_reply"].contract == 2
      assert PromptDocument.deployment(data, "support_reply", 2).contract == 2
      assert PromptDocument.deployment(data, "support_reply") == nil
      assert Resolver.resolve(data, "support_reply") == {:error, :unresolved}
      assert {:ok, %{contract: 2}} = Resolver.resolve(data, "support_reply", contract: 2)
    end

    test "the single view of an aggregate document is the lowest contract" do
      data = decode!(ContractFixtures.bundle([2, 1]))

      assert data.deployments["support_reply"].contract == 1
      assert PromptDocument.contract_refs(data) == [{"support_reply", 1}, {"support_reply", 2}]
    end

    test "reads the server shape of a key that has no contract 1" do
      bundle = ContractFixtures.bundle([2])
      server = %{bundle | "deployments" => %{}}
      data = decode!(server)

      assert Resolver.resolve(data, "support_reply") == {:error, :unresolved}
      assert {:ok, %{contract: 2}} = Resolver.resolve(data, "support_reply", contract: 2)
    end
  end

  describe "resolution" do
    test "each contract has its own metadata, deployment, version and model" do
      PromptOnSDK.Test.put_prompt_document(ContractFixtures.bundle([1, 2]))

      for contract <- [1, 2] do
        assert {:ok, prompt} = PromptOnSDK.prompt("support_reply", contract: contract)
        assert prompt.contract == contract
        assert prompt.model == "provider/model-v#{contract}"
        assert prompt.prompt_version.number == contract
        assert prompt.params == %{"max_tokens" => contract * 100}
        assert prompt.payload_policy.max_bytes == contract * 100_000
        assert [%{name: name}] = prompt.variables
        assert name == "input_v#{contract}"
        assert prompt.template_names == ["default"]
      end

      assert {:ok, %{contract: 1}} = PromptOnSDK.prompt("support_reply")
      assert PromptOnSDK.prompt("support_reply", contract: 3) == {:error, :unresolved}
      assert PromptOnSDK.prompt("nope", contract: 2) == {:error, :unknown_prompt}
    end

    test "invalid contract options are errors" do
      PromptOnSDK.Test.put_prompt_document(ContractFixtures.bundle([1]))
      data = decode!(ContractFixtures.bundle([1]))

      for bad <- [0, -1, "1", 1.0, nil] do
        opts = [contract: bad]
        assert PromptOnSDK.prompt("support_reply", opts) == {:error, :invalid_contract}
        assert PromptOnSDK.template_names("support_reply", opts) == {:error, :invalid_contract}
        assert Resolver.resolve(data, "support_reply", opts) == {:error, :invalid_contract}

        assert PromptOnSDK.refresh_prompt_document("support_reply", opts) ==
                 {:error, :invalid_contract}
      end
    end

    test "prepared input of one contract is not logged by the other" do
      Application.put_env(:prompton_sdk, :mode, :test)
      PromptOnSDK.Test.put_prompt_document(ContractFixtures.bundle([1, 2]))

      {:ok, v1} = PromptOnSDK.prompt("support_reply")
      {:ok, v2} = PromptOnSDK.prompt("support_reply", contract: 2)
      {:ok, _} = PromptOnSDK.request(v1, %{input_v1: "one"})
      {:ok, _} = PromptOnSDK.request(v2, %{input_v2: "two"})

      for prompt <- [v1, v2], do: PromptOnSDK.track(prompt, %{}, fn -> {:ok, %{}} end)

      assert [first, second] = PromptOnSDK.Test.logged()
      assert [%{"content" => "v1 one"}] = first["input"]["messages"]
      assert [%{"content" => "v2 two"}] = second["input"]["messages"]
    end
  end

  describe "PromptOnSDK.Test.stub/2" do
    test "stubs several contracts of one key and replaces them independently" do
      stub = fn contract, model ->
        PromptOnSDK.Test.stub("support_reply",
          contract: contract,
          model: model,
          messages: [%{role: "user", content: "contract #{contract}"}]
        )
      end

      stub.(2, "m/two")
      assert PromptOnSDK.prompt("support_reply") == {:error, :unresolved}

      stub.(1, "m/one")
      stub.(2, "m/two-new")

      assert {:ok, %{model: "m/one"} = v1} = PromptOnSDK.prompt("support_reply")
      assert {:ok, %{model: "m/two-new"} = v2} = PromptOnSDK.prompt("support_reply", contract: 2)
      assert {:ok, [%{content: "contract 1"}]} = PromptOnSDK.messages(v1, %{})
      assert {:ok, [%{content: "contract 2"}]} = PromptOnSDK.messages(v2, %{})

      assert_raise ArgumentError, fn -> stub.(0, "m/zero") end
    end
  end

  describe "demand fetch" do
    test "contracts fetch, ETag-validate and expire independently" do
      serve_contracts()
      start_sdk()

      assert {:ok, %{etag: ~s("c1-1")}} = PromptOnSDK.prompt("support_reply")
      assert {:ok, %{etag: ~s("c2-1")}} = PromptOnSDK.prompt("support_reply", contract: 2)
      assert {:ok, %{model: "provider/model-v1"}} = PromptOnSDK.prompt("support_reply")
      assert fetched() == [{1, nil}, {2, nil}]

      age(2)
      serve_contracts(2)

      assert {:ok, %{etag: ~s("c1-1")}} = PromptOnSDK.prompt("support_reply")
      assert {:ok, %{etag: ~s("c2-2")}} = PromptOnSDK.prompt("support_reply", contract: 2)
      assert fetched() == [{1, nil}, {2, nil}, {2, ~s("c2-1")}]

      age(1)
      FakeClient.set(:fetch_prompt, fn _key, _etag, _opts -> {:ok, %{status: 304}} end)

      assert {:ok, %{etag: ~s("c1-1")}} = PromptOnSDK.prompt("support_reply")
      assert List.last(fetched()) == {1, ~s("c1-1")}
    end

    test "concurrent contracts do not share an in-flight request" do
      test_pid = self()

      FakeClient.set(:fetch_prompt, fn "support_reply", nil, opts ->
        send(test_pid, {:started, opts[:contract], self()})

        receive do
          :go -> ok_200(ContractFixtures.detail(opts[:contract]), ~s("e#{opts[:contract]}"))
        end
      end)

      start_sdk()

      tasks =
        for contract <- [1, 2, 2] do
          Task.async(fn -> PromptOnSDK.prompt("support_reply", contract: contract) end)
        end

      assert_receive {:started, 1, one}, 500
      assert_receive {:started, 2, two}, 500
      send(one, :go)
      send(two, :go)

      assert [{:ok, %{contract: 1}}, {:ok, %{contract: 2}}, {:ok, %{contract: 2}}] =
               Task.await_many(tasks, 1_500)

      assert length(FakeClient.calls(:fetch_prompt)) == 2
    end

    test "the attempt gate of a failed contract does not block another" do
      FakeClient.set(:fetch_prompt, fn "support_reply", _etag, opts ->
        case opts[:contract] do
          2 -> {:ok, %{status: 404, body: "not found"}}
          1 -> ok_200(ContractFixtures.detail(1), ~s("e1"))
        end
      end)

      start_sdk()

      assert PromptOnSDK.prompt("support_reply", contract: 2) == {:error, :not_ready}
      assert {:ok, %{contract: 1}} = PromptOnSDK.prompt("support_reply")
      assert PromptOnSDK.prompt("support_reply", contract: 2) == {:error, :unresolved}
      assert length(FakeClient.calls(:fetch_prompt)) == 2
    end

    test "a response for another contract is not cached" do
      attach_telemetry([[:prompton, :prompt_document, :fetch_error]])

      # A server without contract support ignores the parameter and omits the field.
      FakeClient.set(:fetch_prompt, fn "support_reply", _etag, _opts ->
        {_, detail} = pop_in(ContractFixtures.detail(1), ["deployment", "contract"])
        ok_200(detail, ~s("e1"))
      end)

      start_sdk()

      assert PromptOnSDK.prompt("support_reply", contract: 2) == {:error, :not_ready}
      assert Store.get() == nil

      assert_receive {:telemetry, _, _,
                      %{contract: 2, reason: {:contract_mismatch, "support_reply", 2, [1]}}},
                     500
    end
  end

  describe "disk cache and bundle" do
    test "every contract persists and restarts with its own bytes and ETag" do
      path = tmp_path("cache.json")
      serve_contracts()
      start_sdk(disk_cache: path)

      # Contract 2 first, so the base body of the file is not contract 1.
      assert {:ok, _} = PromptOnSDK.prompt("support_reply", contract: 2)
      assert {:ok, _} = PromptOnSDK.prompt("support_reply")

      eventually(fn ->
        meta = Store.read_meta(path)

        Enum.sort(Map.keys(meta["prompt_bodies"] || %{})) ==
          ["support_reply@c1", "support_reply@c2"]
      end)

      assert Store.read_meta(path)["prompts"]["support_reply@c1"]["etag"] == ~s("c1-1")

      stop_supervised!(PromptOnSDK)
      Store.erase()
      PromptOnSDK.Config.erase()
      FakeClient.reset()

      FakeClient.set(:fetch_prompt, fn "support_reply", _etag, _opts ->
        {:ok, %{status: 304}}
      end)

      start_sdk(disk_cache: path)

      for contract <- [1, 2] do
        assert {:ok, prompt} = PromptOnSDK.prompt("support_reply", contract: contract)
        assert prompt.model == "provider/model-v#{contract}"
        assert prompt.etag == ~s("c#{contract}-1")
      end

      assert Enum.sort(fetched()) == [{1, ~s("c1-1")}, {2, ~s("c2-1")}]
    end

    test "a sidecar keyed by bare prompt key is read as contract 1" do
      path = tmp_path("legacy.json")
      body = Jason.encode!(ContractFixtures.detail(1))

      :ok =
        Store.write_file(path, body, %{
          "prompts" => %{"support_reply" => %{"etag" => "old-etag"}},
          "prompt_bodies" => %{"support_reply" => body}
        })

      assert {:ok, entry} = Store.load_file(path, :disk, "production")
      assert Store.prompt_meta(entry, "support_reply", 1).etag == "old-etag"
      assert Map.keys(entry.prompt_bodies) == [{"support_reply", 1}]
    end

    test "export assembles every contract and both resolve offline" do
      out = tmp_path("bundle.json")

      set_list(
        for contract <- [2, 1],
            do: %{"key" => "support_reply", "contract" => contract, "kind" => "chat"}
      )

      serve_contracts()
      assert {:ok, _} = Export.export(export_config(), out)
      assert fetched() == [{1, nil}, {2, nil}]

      bundle = out |> File.read!() |> Jason.decode!()
      assert Map.keys(bundle["contracts"]["support_reply"]) == ["1", "2"]
      assert bundle["deployments"]["support_reply"]["contract"] == 1
      assert bundle["prompts"]["support_reply"]["default_params"] == %{"max_tokens" => 100}

      FakeClient.reset()
      PromptOnSDK.Config.erase()
      start_sdk(mode: :offline, api_key: nil, bundle: {:file, out})

      for contract <- [1, 2] do
        assert {:ok, prompt} = PromptOnSDK.prompt("support_reply", contract: contract)
        assert prompt.source == :bundle
        assert prompt.model == "provider/model-v#{contract}"
      end

      assert FakeClient.calls() == []
    end

    test "export of a key without contract 1 uses the lowest contract as the single view" do
      out = tmp_path("later.json")
      serve_contracts()
      list = [%{"key" => "support_reply", "contract" => 2, "kind" => "chat"}]
      set_list(list)

      assert {:ok, _} = Export.export(export_config(), out)
      bundle = out |> File.read!() |> Jason.decode!()
      assert bundle["deployments"]["support_reply"]["contract"] == 2

      data = decode!(bundle)
      assert Resolver.resolve(data, "support_reply") == {:error, :unresolved}
      assert {:ok, %{contract: 2}} = Resolver.resolve(data, "support_reply", contract: 2)
    end

    test "export rejects invalid contracts and mismatching details" do
      out = tmp_path("bad.json")
      config = export_config()
      item = %{"key" => "support_reply", "contract" => 2, "kind" => "chat"}

      set_list([item, item])

      assert Export.export(config, out) ==
               {:error, {:invalid_prompt_list, {:duplicate_contract, {"support_reply", 2}}}}

      set_list([%{item | "contract" => "2"}])
      assert {:error, {:invalid_prompt_list, {:invalid_contract, _}}} = Export.export(config, out)

      set_list([item])

      FakeClient.set(:fetch_prompt, fn _key, _etag, _opts ->
        ok_200(ContractFixtures.detail(1), "e")
      end)

      assert Export.export(config, out) ==
               {:error, {:detail, "support_reply", {:contract_mismatch, "support_reply", 2}}}

      refute File.exists?(out)
    end
  end

  defp export_config do
    PromptOnSDK.Config.load(
      client: FakeClient,
      base_url: "http://x/api/v1",
      api_key: "ptn_production_k"
    )
  end

  defp set_list(items) do
    FakeClient.set(:fetch_prompts, fn nil, _opts ->
      list = %{
        "schema_version" => 1,
        "project" => "heydiary",
        "environment" => "production",
        "prompts" => items
      }

      {:ok, %{status: 200, body: list}}
    end)
  end
end
