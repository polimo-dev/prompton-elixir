defmodule PromptOnSDK.Test do
  @moduledoc """
  Test mode helpers (§7.6). With `config :prompton_sdk, mode: :test`:

  * There is no HTTP at all: the prompt document loader is idle, and `PromptOnSDK.log/1` /
    `feedback/1` send `{:prompton_log, gen}` / `{:prompton_feedback, map}` to the
    **calling process** instead of the Buffer. `Oban.Testing.perform_job/3` runs in the calling
    process too, so you can `assert_receive` directly. The supervisor (`{PromptOnSDK, []}`) need
    not be started: the document lives in `:persistent_term`, so no process is required.
  * Documents are injected with `put_prompt_document/1` (map, JSON file, or
    `PromptOnSDK.PromptDocument.t()`) or
    `stub/2` (a minimal entry for one Prompt).

  ## Usage

      # test_helper.exs
      Application.put_env(:prompton_sdk, :mode, :test)

      # in a test
      setup do
        PromptOnSDK.Test.stub("support_reply", %{model: "openai/gpt-4o-mini",
          messages: [
            %{role: "system", content: "You are a friendly support agent for Acme. Answer in two or three sentences; if you are not sure, say so and offer to escalate."},
            %{role: "user", content: "{{ question }}"}
          ],
          params: %{temperature: 0.3}})
        on_exit(&PromptOnSDK.Test.clear/0)
      end

      test "worker records a log" do
        assert :ok = perform_job(MyApp.Workers.SupportReply, %{...})
        # partial match (map pattern)
        assert_logged(%{"prompt_key" => "support_reply", "status" => "ok"})
      end

  `stub/2` **accumulates** onto the existing test document (multiple Prompts). `put_prompt_document/1`
  replaces it as a whole. `stub/2` options: `model:` (required, the provider model string),
  `provider:` (default `:openrouter`), `messages:` (chat) or `text_template:` (text), `kind:`
  (default `:chat`; `:embedding` has no prompt), `params:`, `provider_options:`,
  `payload_policy:`, `variables:`, `contract:` (default `1`), `environment:`.

  ## Several contracts of one prompt

  Each `contract:` is stubbed on its own; the stubbed prompt version number equals the contract.

      PromptOnSDK.Test.stub("support_reply", model: "openai/gpt-4o-mini",
        messages: [%{role: "user", content: "{{ question }}"}])
      PromptOnSDK.Test.stub("support_reply", contract: 2, model: "openai/gpt-5-mini",
        messages: [%{role: "user", content: "{{ ticket }}"}])

      {:ok, v1} = PromptOnSDK.prompt("support_reply")
      {:ok, v2} = PromptOnSDK.prompt("support_reply", contract: 2)
  """

  alias PromptOnSDK.PromptDocument
  alias PromptOnSDK.Snapshot.Store

  @doc """
  Injects a prompt document: a `map` (§6.2 format, string/atom keys) | `{:file, path}` (JSON) |
  `PromptOnSDK.PromptDocument.t()`. `source: :manual`, `etag: "test"`. Raises on a decode
  failure.
  """
  @spec put_prompt_document(map() | {:file, String.t()} | PromptDocument.t(), keyword()) :: :ok
  def put_prompt_document(document, opts \\ [])

  def put_prompt_document({:file, path}, opts) do
    case PromptDocument.decode_json(File.read!(path)) do
      {:ok, data, _warnings} ->
        put_prompt_document(data, opts)

      {:error, reason} ->
        raise ArgumentError, "invalid prompt document file #{path}: #{inspect(reason)}"
    end
  end

  def put_prompt_document(%PromptDocument{} = data, opts) do
    Store.put(
      Store.new_entry(data, Keyword.get(opts, :source, :manual),
        etag: Keyword.get(opts, :etag, "test"),
        last_modified: Keyword.get(opts, :last_modified)
      )
    )
  end

  def put_prompt_document(map, opts) when is_map(map) do
    case PromptDocument.decode(map) do
      {:ok, data, _warnings} -> put_prompt_document(data, opts)
      {:error, reason} -> raise ArgumentError, "invalid prompt document: #{inspect(reason)}"
    end
  end

  @doc """
  Builds a minimal schema v1 prompt document entry for one Prompt and merges it into the current
  test document (creating one if there is none). One Deployment pin → one PromptVersion/Model.
  Calling it again for the same prompt and contract replaces that contract's default pin and
  leaves the other contracts alone.
  """
  @spec stub(String.t() | atom(), map() | keyword()) :: :ok
  def stub(prompt_key, spec) do
    key = to_string(prompt_key)
    spec = Map.new(spec)
    kind = Map.get(spec, :kind, :chat)

    contract = stub_contract(spec)

    model = Map.get(spec, :model) || raise ArgumentError, "stub/2 requires :model"
    provider = to_string(Map.get(spec, :provider, :openrouter))
    model_key = "#{provider}:#{model}"

    # Versions are keyed `<prompt>@<number>`, so each contract needs its own number.
    prompt_version =
      case stub_prompt_version(key, kind, spec) do
        nil -> nil
        version -> %{version | "number" => contract}
      end

    document = %{
      "schema_version" => 1,
      "environment" => Map.get(spec, :environment),
      "prompts" => %{key => stub_prompt(kind, spec)},
      "deployments" =>
        if(prompt_version,
          do: %{key => stub_deployment(contract, model, spec)},
          else: %{}
        ),
      "prompt_versions" =>
        if(prompt_version, do: %{"#{key}@#{contract}" => prompt_version}, else: %{}),
      "models" => %{model_key => stub_model(provider, model, spec)}
    }

    {:ok, uc_data, _} = PromptDocument.decode(document)

    base =
      case Store.get() do
        %{source: :manual, data: %PromptDocument{} = data} -> data
        _ -> %PromptDocument{environment: Map.get(spec, :environment)}
      end

    put_prompt_document(merge_stub(base, uc_data, key, contract), [])
  end

  defp stub_contract(spec) do
    case Map.get(spec, :contract, 1) do
      contract when is_integer(contract) and contract > 0 -> contract
      other -> raise ArgumentError, "stub/2 :contract must be positive, got #{inspect(other)}"
    end
  end

  defp merge_stub(%PromptDocument{} = base, stubbed, key, contract) do
    if PromptDocument.deployment(stubbed, key, contract) do
      PromptDocument.merge(base, stubbed, key, contract)
    else
      # No deployment (embedding): only the metadata and model are added.
      %PromptDocument{
        base
        | prompts: Map.merge(stubbed.prompts, base.prompts),
          models: Map.merge(base.models, stubbed.models)
      }
    end
  end

  defp stub_prompt_version(_key, :embedding, _spec), do: nil

  defp stub_prompt_version(key, :text, spec) do
    %{
      "prompt" => key,
      "kind" => "text",
      "number" => 1,
      "engine" => to_string(Map.get(spec, :engine, :liquid)),
      "text_template" => Map.get(spec, :text_template) || ""
    }
  end

  defp stub_prompt_version(key, :decision, spec) do
    %{
      "prompt" => key,
      "kind" => "decision",
      "number" => 1,
      "engine" => to_string(Map.get(spec, :engine, :liquid)),
      "decision" => Map.get(spec, :decision)
    }
  end

  defp stub_prompt_version(key, _chat, spec) do
    %{
      "prompt" => key,
      "number" => 1,
      "kind" => "chat",
      "engine" => to_string(Map.get(spec, :engine, :liquid)),
      "messages" => Map.get(spec, :messages) || [],
      "tools" => Map.get(spec, :tools)
    }
  end

  defp stub_prompt(kind, spec) do
    %{
      "kind" => to_string(kind),
      "variables" => Map.get(spec, :variables, []),
      "default_params" => %{},
      "payload_policy" => Map.get(spec, :payload_policy)
    }
  end

  defp stub_deployment(contract, model, spec) do
    %{
      "revision" => "v2026.09.30-#{contract}",
      "contract" => contract,
      "provider" => to_string(Map.get(spec, :provider, :openrouter)),
      "model" => model,
      "prompt_version" => contract,
      "api" => Map.get(spec, :api),
      "request_path" => Map.get(spec, :request_path),
      "params" => Map.get(spec, :params, %{}),
      "provider_options" => Map.get(spec, :provider_options, %{})
    }
  end

  defp stub_model(provider, model, _spec) do
    %{
      "provider" => provider,
      "model" => model,
      "display_name" => model,
      "metadata" => %{},
      "provider_options" => %{},
      "capabilities" => []
    }
  end

  @doc "Clears the test document (`PromptOnSDK.prompt/2` → `{:error, :not_ready}`)."
  @spec clear() :: :ok
  def clear do
    Store.erase()
    :ok
  end

  @doc """
  Asserts with a pattern on a `{:prompton_log, gen}` message received by the calling
  process (`assert_receive`). `gen` is a **string-keyed** map in the §6.4 format (after the
  payload policy is applied). Returns the matched gen.

      gen = assert_logged(%{"prompt_key" => "support_reply"})
      assert gen["status"] == "ok"
  """
  defmacro assert_logged(pattern, timeout \\ 100) do
    quote do
      ExUnit.Assertions.assert_receive(
        {:prompton_log, unquote(pattern) = gen},
        unquote(timeout)
      )

      gen
    end
  end

  @doc "The `{:prompton_feedback, map}` variant."
  defmacro assert_feedback(pattern, timeout \\ 100) do
    quote do
      ExUnit.Assertions.assert_receive(
        {:prompton_feedback, unquote(pattern) = fb},
        unquote(timeout)
      )

      fb
    end
  end

  @doc "Drains every log map accumulated so far in the calling process's mailbox (in order)."
  @spec logged() :: [map()]
  def logged, do: drain([])

  defp drain(acc) do
    receive do
      {:prompton_log, gen} -> drain([gen | acc])
    after
      0 -> Enum.reverse(acc)
    end
  end
end
