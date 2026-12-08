defmodule PromptOnSDK.Resolution do
  @moduledoc false

  @type message :: %{
          required(:role) => String.t(),
          optional(:content) => term(),
          optional(:name) => String.t() | nil
        }

  @type source :: :remote | :disk | :bundle | :manual

  @type t :: %__MODULE__{
          prompt_key: String.t(),
          contract: pos_integer(),
          kind: :chat | :decision | :text | :embedding,
          template: String.t() | nil,
          deployment_id: String.t() | nil,
          deployment_revision: String.t() | nil,
          prompt_version_id: String.t() | nil,
          prompt_version_number: non_neg_integer() | nil,
          engine: :liquid | :raw | nil,
          model_id: String.t() | nil,
          model: String.t() | nil,
          provider: atom() | nil,
          api: :chat_completions | :decisions | nil,
          request_path: String.t() | nil,
          decision: map() | nil,
          params: map(),
          provider_options: map(),
          messages: [message()] | nil,
          tools: map() | nil,
          text_template: String.t() | nil,
          variables: [map()],
          source: source(),
          etag: String.t() | nil,
          payload_policy: map() | nil,
          warnings: [term()]
        }

  defstruct prompt_key: nil,
            contract: 1,
            kind: nil,
            template: nil,
            deployment_id: nil,
            deployment_revision: nil,
            prompt_version_id: nil,
            prompt_version_number: nil,
            engine: nil,
            model_id: nil,
            model: nil,
            provider: nil,
            api: nil,
            request_path: nil,
            decision: nil,
            params: %{},
            provider_options: %{},
            messages: nil,
            tools: nil,
            text_template: nil,
            variables: [],
            source: :remote,
            etag: nil,
            payload_policy: nil,
            warnings: []
end
