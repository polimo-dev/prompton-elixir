defmodule PromptOnSDK.Resolver do
  @moduledoc false

  alias PromptOnSDK.{Params, PromptDocument, Resolution}

  @type error :: :unknown_prompt | :unresolved | :unknown_template | :invalid_contract

  @default_template "default"

  @doc false
  @spec default_template() :: String.t()
  def default_template, do: @default_template

  @doc false
  # The `contract:` option, 1 when omitted. `opts` may also be a map, as `template:` allows.
  @spec contract(keyword() | map()) :: {:ok, pos_integer()} | {:error, :invalid_contract}
  def contract(opts) do
    case Access.fetch(opts, :contract) do
      :error -> {:ok, 1}
      {:ok, contract} when is_integer(contract) and contract > 0 -> {:ok, contract}
      {:ok, _other} -> {:error, :invalid_contract}
    end
  end

  @doc false
  @spec resolve(PromptDocument.t(), String.t() | atom(), keyword()) ::
          {:ok, Resolution.t()} | {:error, error()}
  def resolve(%PromptDocument{} = snapshot, prompt_key, opts \\ []) do
    with {:ok, contract} <- contract(opts),
         {:ok, prompt} <- fetch_prompt(snapshot, to_key(prompt_key), contract),
         {:ok, deployment} <- fetch_deployment(prompt),
         {:ok, prompt_name, version_id} <- pick_prompt(prompt, deployment, opts[:template]) do
      resolution = build_resolution(snapshot, prompt, deployment, prompt_name, version_id, opts)
      {:ok, %{resolution | contract: contract}}
    end
  end

  @doc false
  @spec template_names(PromptDocument.t(), String.t() | atom(), keyword()) ::
          {:ok, [String.t()]} | {:error, :unknown_prompt | :invalid_contract}
  def template_names(%PromptDocument{} = snapshot, prompt_key, opts \\ []) do
    with {:ok, contract} <- contract(opts),
         {:ok, prompt} <- fetch_prompt(snapshot, to_key(prompt_key), contract) do
      case Map.get(prompt, :deployment) do
        %{template_pins: pins} when is_map(pins) -> {:ok, pins |> Map.keys() |> Enum.sort()}
        _ -> {:ok, []}
      end
    end
  end

  # ---------------------------------------------------------------------------

  defp fetch_prompt(snapshot, key, contract) do
    case PromptDocument.prompt(snapshot, key, contract) do
      nil -> {:error, :unknown_prompt}
      prompt -> {:ok, prompt}
    end
  end

  defp fetch_deployment(prompt) do
    case Map.get(prompt, :deployment) do
      %{} = deployment -> {:ok, deployment}
      _ -> {:error, :unresolved}
    end
  end

  # `kind :embedding` has no template: a given name is ignored and only the model is resolved.
  defp pick_prompt(%{kind: :embedding}, _deployment, _requested), do: {:ok, nil, nil}

  defp pick_prompt(_prompt, deployment, requested) do
    name = to_key(requested) || @default_template

    case Map.fetch(deployment.template_pins || %{}, name) do
      {:ok, version_id} -> {:ok, name, version_id}
      :error -> {:error, :unknown_template}
    end
  end

  defp build_resolution(snapshot, prompt, deployment, prompt_name, version_id, opts) do
    {prompt_version, warnings} =
      lookup(snapshot.prompt_versions, version_id, :missing_prompt_version, [])

    {model, warnings} = lookup(snapshot.models, deployment.model_id, :missing_model, warnings)

    kind = serving_kind(snapshot, prompt, prompt_version)

    %Resolution{
      prompt_key: prompt.key,
      kind: kind,
      template: prompt_name,
      deployment_id: legacy_resource_id(snapshot, deployment),
      deployment_revision: deployment.revision,
      prompt_version_id: legacy_resource_id(snapshot, prompt_version),
      prompt_version_number: prompt_version && prompt_version.number,
      engine: prompt_version && prompt_version.engine,
      model_id: legacy_resource_id(snapshot, model),
      model: model && model.model_id,
      provider: model && model.provider,
      api: Map.get(deployment, :api),
      request_path: Map.get(deployment, :request_path),
      decision: prompt_version && Map.get(prompt_version, :decision),
      params: Params.merge(prompt.default_params, deployment.params),
      provider_options:
        Params.merge(model && model.provider_options, deployment.provider_options),
      messages: template_messages(kind, prompt_version),
      tools: template_tools(prompt_version),
      text_template: template_text(kind, prompt_version),
      variables: prompt.variables,
      source: Keyword.get(opts, :source, :remote),
      etag: Keyword.get(opts, :etag),
      payload_policy: prompt.payload_policy,
      warnings: warnings
    }
  end

  defp legacy_resource_id(_snapshot, _resource), do: nil

  defp serving_kind(_snapshot, _prompt, %{kind: kind}) when not is_nil(kind), do: kind
  defp serving_kind(_snapshot, %{kind: :embedding}, _version), do: :embedding
  defp serving_kind(_snapshot, _prompt, _version), do: nil

  defp template_messages(:chat, %{messages: messages}) when is_list(messages), do: messages
  defp template_messages(_, _), do: nil

  defp template_tools(%{tools: tools}) when is_map(tools), do: tools
  defp template_tools(_), do: nil

  defp template_text(:text, %{text_template: text}) when is_binary(text), do: text
  defp template_text(_, _), do: nil

  defp lookup(_map, nil, _tag, warnings), do: {nil, warnings}

  defp lookup(map, id, tag, warnings) do
    case Map.fetch(map, id) do
      {:ok, entry} -> {entry, warnings}
      :error -> {nil, warnings ++ [{tag, id}]}
    end
  end

  defp to_key(key) when is_binary(key), do: key
  defp to_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp to_key(_key), do: nil
end
