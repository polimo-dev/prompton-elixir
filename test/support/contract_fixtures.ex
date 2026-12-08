defmodule PromptOnSDK.ContractFixtures do
  @moduledoc """
  Schema v1 documents of one prompt key with several application contracts, in the shapes of
  `GET /prompts/:key?contract=N` and of an aggregate bundle. Contract N pins prompt version N,
  uses model `provider/model-vN` and renders the variable `input_vN`.
  """

  @doc "The `GET /prompts/:key?contract=N` response."
  def detail(contract, opts \\ []) do
    key = Keyword.get(opts, :key, "support_reply")
    model = Keyword.get(opts, :model, "provider/model-v#{contract}")

    %{
      "schema_version" => 1,
      "project" => "heydiary",
      "environment" => "production",
      "prompt" => Map.put(prompt(contract), "key", key),
      "deployment" => deployment(contract, model),
      "prompt_version" => version(key, contract),
      "model" => %{"provider" => "openrouter", "model" => model}
    }
  end

  @doc "An aggregate document holding exactly the given contracts of `support_reply`."
  def bundle(contracts) do
    details = Map.new(contracts, &{&1, detail(&1)})
    lowest = details[Enum.min(contracts)]

    %{
      "schema_version" => 1,
      "project" => "heydiary",
      "environment" => "production",
      "prompts" => %{"support_reply" => Map.delete(lowest["prompt"], "key")},
      "deployments" => %{"support_reply" => lowest["deployment"]},
      "contracts" => %{
        "support_reply" =>
          Map.new(details, fn {contract, detail} ->
            {Integer.to_string(contract),
             %{
               "prompt" => Map.delete(detail["prompt"], "key"),
               "deployment" => detail["deployment"]
             }}
          end)
      },
      "prompt_versions" =>
        Map.new(details, fn {c, detail} -> {"support_reply@#{c}", detail["prompt_version"]} end),
      "models" =>
        Map.new(details, fn {c, detail} ->
          {"openrouter:provider/model-v#{c}", detail["model"]}
        end)
    }
  end

  defp prompt(contract) do
    %{
      "kind" => "chat",
      "variables" => [%{"name" => "input_v#{contract}", "type" => "string", "required" => true}],
      "default_params" => %{"max_tokens" => contract * 100},
      "payload_policy" => %{"mode" => "full", "max_bytes" => contract * 100_000}
    }
  end

  defp deployment(contract, model) do
    %{
      "revision" => "v2026.09.30-#{contract}",
      "contract" => contract,
      "provider" => "openrouter",
      "model" => model,
      "prompt_version" => contract,
      "api" => "chat_completions",
      "request_path" => "/api/v1/chat/completions"
    }
  end

  defp version(key, contract) do
    %{
      "prompt" => key,
      "number" => contract,
      "kind" => "chat",
      "engine" => "liquid",
      "messages" => [%{"role" => "user", "content" => "v#{contract} {{ input_v#{contract} }}"}]
    }
  end
end
