defmodule PromptOnSDK do
  @moduledoc """
  Top-level module of the PromptOn Elixir SDK: the public API (§7.4).

  The package is split into two layers.

  * **Pure core** (no processes, no HTTP): `PromptOnSDK.PromptDocument`,
    `PromptOnSDK.Template`, `PromptOnSDK.StopKind`, `PromptOnSDK.Params`.
  * **Runtime**: `PromptOnSDK.Supervisor` (local loader / demand fetcher,
    `PromptOnSDK.TaskSupervisor`, the `PromptOnSDK.Buffer` batcher), `PromptOnSDK.Config`,
    `PromptOnSDK.Client` (+ `Client.Req`), `PromptOnSDK.Payload` (payload policy),
    `PromptOnSDK.Prompt` (`messages/3`, `text/3`, `track/3`), `PromptOnSDK.Result`, the
    `PromptOnSDK.OpenRouter` request adapter, `PromptOnSDK.UUIDv7`, the test mode
    `PromptOnSDK.Test`, and `mix prompton.export`.

  ## Getting started

      # config/runtime.exs
      config :prompton_sdk,
        api_key: System.fetch_env!("PTN_API_KEY"),
        base_url: "https://prompton.example/api/v1",
        disk_cache: "/var/lib/myapp/prompton_prompts.production.json",
        bundle: {:file, Application.app_dir(:myapp, "priv/prompton/prompts.production.json")}

      # application.ex
      children = [MyApp.Repo, {PromptOnSDK, []}, Oban, MyAppWeb.Endpoint]

  ## Call flow

      question = "My invoice shows two charges this month."
      history = load_conversation_messages(ticket_id)

      {:ok, prompt} = PromptOnSDK.prompt("support_reply")
      {:ok, request} = PromptOnSDK.request(prompt, %{language: "ko", plan: "pro"})
      input_messages = request.body["messages"] ++ history ++ [%{"role" => "user", "content" => question}]
      body = Map.put(request.body, "messages", input_messages)

      PromptOnSDK.track(prompt, %{end_user_ref: "cust_8f31", trace_id: "ticket:88213",
                                    input_messages: input_messages,
                                    variables: %{language: "ko", plan: "pro"},
                                    context: %{language: "ko", plan: "pro"}}, fn ->
        case Req.post(url, json: body) do
          {:ok, %{status: 200, body: resp}} -> {:ok, PromptOnSDK.Result.from_openai(resp)}
          {:ok, %{status: s, body: b}}      -> {:error, %{kind: :http_5xx, status: s, message: inspect(b)}}
          {:error, e}                       -> {:error, %{kind: :transport, message: inspect(e)}}
        end
      end)

  ## Errors (§7.7)

  * `prompt/2`: `{:error, :not_ready}` (no prompt document: remote, disk, and bundle all failed),
    `{:error, :unknown_prompt}`, `{:error, :unresolved}` (no deployment of that contract),
    `{:error, :unknown_template}` (the deployment has no template with that name),
    `{:error, :invalid_contract}` (`contract:` is not a positive integer)
  * `messages/3` / `text/3`: `{:error, reason}` where `reason` is `:wrong_kind`,
    `:no_template`, `{:missing_variable, name}`, `{:render, reason}`, or `{:parse, reason}`
  * `log/1`, `feedback/1`: **never raise** (`:ok`).

  ## Application contracts

  A prompt key can serve several application contracts at once, each with its own deployment,
  variables and kind. Name the one this code is written for with `contract:` (default `1`):

      {:ok, prompt} = PromptOnSDK.prompt("support_reply", contract: 2)

  Each `{prompt key, contract}` is fetched, cached and expired on its own, and one contract is
  never served in place of another.

  ## Rendering and `variables`

  `messages/3` and `text/3` return only provider input and do not mutate the immutable Prompt
  struct. To keep named-prompt evidence aligned in the common flow, a successful
  `messages/3`/`text/3` call with `template: "name"` stores a process-local, one-shot prompt
  selection. The next `track/3` for the same prompt consumes and clears it, so the log records the
  matching `template`/`prompt_version_number` even when track meta omits `template:`. Render failures,
  default renders, and explicit `track(..., template: ...)` clear or override the stored selection.
  To record the pre-render variable values in the log, pass the same map as `meta.variables` of
  `track/3` (see the example above). Request context (free-form tags such as language or plan) is
  passed the same way, as `meta.context`; prompt selection no longer looks at the context (ADR
  0007, revised 2026-09-01).
  """

  require Logger

  alias PromptOnSDK.{
    Buffer,
    Config,
    Decisions,
    Payload,
    Prompt,
    Resolution,
    Resolver,
    Snapshot,
    Template,
    UUIDv7
  }

  alias PromptOnSDK.Snapshot.Store

  @version Mix.Project.config()[:version]
  @no_buffer_warn_key {PromptOnSDK, :no_buffer_warned_at}
  @warn_interval 60_000

  @doc "SDK version."
  @spec version() :: String.t()
  def version, do: @version

  @doc """
  Child spec: `{PromptOnSDK, opts}`. `opts` are `PromptOnSDK.Config` keys (they override the app
  env).
  """
  @spec child_spec(keyword()) :: Supervisor.child_spec()
  def child_spec(opts \\ []) do
    %{
      id: __MODULE__,
      start: {PromptOnSDK.Supervisor, :start_link, [opts]},
      type: :supervisor
    }
  end

  # ---------------------------------------------------------------------------
  # prompt / messages/text / options

  @doc """
  Prompt key -> `%PromptOnSDK.Prompt{}`. `opts`: `contract:` (the application contract, a positive
  integer, default `1`) and `template:` (the template name to pick, default `"default"`). In live
  mode the SDK may first perform a demand config fetch for that prompt contract, sharing an
  in-flight fetch with concurrent callers for the same key and contract.
  """
  @spec prompt(String.t() | atom(), keyword()) ::
          {:ok, Prompt.t()}
          | {:error,
             :not_ready | :unknown_prompt | :unresolved | :unknown_template | :invalid_contract}
  def prompt(prompt_key, opts \\ []) do
    with {:ok, contract} <- Resolver.contract(opts),
         {:ok, r} <- do_resolve(prompt_key, contract, opts) do
      template_names =
        case template_names(prompt_key, contract: contract) do
          {:ok, names} -> names
          {:error, _reason} -> []
        end

      {:ok, Prompt.from_resolution(r, template_names)}
    end
  end

  @doc """
  Prepare the deployed provider request. Returns its explicit API, POST method, origin-relative
  path, and rendered JSON body. The application supplies provider credentials and sends it.
  Prompt snapshots must use schema v1 readable resource references.
  `opts` supports `template:`, `params:`, and `provider_options:` overrides. Decisions also accept
  `session_id:`, `trace:`, and `user:` metadata. Protected body fields cannot be overridden.
  """
  @spec request(Prompt.t() | Resolution.t(), map() | nil, keyword()) ::
          {:ok, PromptOnSDK.ProviderRequest.t()} | {:error, term()}
  def request(prompt, variables, opts \\ [])
  def request(%Prompt{} = prompt, variables, opts), do: Prompt.request(prompt, variables, opts)

  def request(%Resolution{} = resolution, variables, opts),
    do: resolution |> Prompt.from_resolution() |> Prompt.request(variables, opts)

  @doc "Render a chat prompt into provider messages."
  @spec messages(Prompt.t(), map() | nil, keyword()) ::
          {:ok, [map()]} | {:error, :wrong_kind | :no_template | Template.render_error()}
  def messages(%Prompt{} = prompt, variables, opts \\ []),
    do: Prompt.messages(prompt, variables, opts)

  @doc "Render a text prompt into a single provider input string."
  @spec text(Prompt.t(), map() | nil, keyword()) ::
          {:ok, String.t()} | {:error, :wrong_kind | :no_template | Template.render_error()}
  def text(%Prompt{} = prompt, variables, opts \\ []),
    do: Prompt.text(prompt, variables, opts)

  @doc "Wrap a provider call and enqueue one monitoring log."
  @spec track(Prompt.t(), keyword() | map(), (-> term())) :: term()
  def track(%Prompt{} = prompt, meta \\ [], fun) when is_function(fun, 0),
    do: Prompt.track(prompt, meta, fun)

  defp do_resolve(prompt_key, contract, opts) do
    t0 = System.monotonic_time()
    key = to_key(prompt_key)

    result =
      with :ok <- Snapshot.ensure_prompt(key, contract) do
        case Store.get() do
          nil ->
            {:error, :not_ready}

          entry ->
            meta = Store.prompt_meta(entry, key, contract)
            data = Store.prompt_document(entry, key, contract)

            Resolver.resolve(data, prompt_key,
              contract: contract,
              template: opts[:template],
              source: meta[:source] || entry.source,
              etag: meta[:etag] || entry.etag
            )
        end
      end

    emit_resolve(prompt_key, contract, result, t0)
    result
  end

  defp emit_resolve(prompt_key, contract, result, t0) do
    meta =
      case result do
        {:ok, r} ->
          %{
            source: r.source,
            template: r.template,
            deployment_id: r.deployment_id,
            deployment_revision: r.deployment_revision,
            result: :ok
          }

        {:error, reason} ->
          %{
            source: nil,
            template: nil,
            deployment_id: nil,
            deployment_revision: nil,
            result: reason
          }
      end

    PromptOnSDK.Telemetry.execute(
      PromptOnSDK.Telemetry.prompt_stop(),
      %{duration: System.monotonic_time() - t0},
      Map.merge(meta, %{prompt_key: to_string(prompt_key), contract: contract})
    )
  end

  @doc """
  The **list of template names** (sorted) pinned by this Prompt's live deployment. `{:ok, []}` when
  there is no deployment. This list is exactly the set of values accepted by `prompt/2`'s
  `template:`. `opts`: `contract:` (default `1`).
  """
  @spec template_names(String.t() | atom(), keyword()) ::
          {:ok, [String.t()]} | {:error, :not_ready | :unknown_prompt | :invalid_contract}
  def template_names(prompt_key, opts \\ []) do
    key = to_key(prompt_key)

    with {:ok, contract} <- Resolver.contract(opts),
         :ok <- Snapshot.ensure_prompt(key, contract) do
      case Store.get() do
        nil ->
          {:error, :not_ready}

        entry ->
          data = Store.prompt_document(entry, key, contract)
          Resolver.template_names(data, prompt_key, contract: contract)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # logging

  @doc "Pre-issues a UUIDv7 log id (for later scoring and for storing the app's own row)."
  @spec log_id() :: String.t()
  def log_id, do: UUIDv7.generate()

  @doc """
  Enqueues one log asynchronously (§6.4 format, atom or string keys). **Never raises.**

  * Fills in `id`/`started_at`/`sdk` when they are absent.
  * Suppresses transport errors whose message is the inspected
    `%Req.TransportError{reason: :closed}`, optionally prefixed with `failed to send request: `.
    Filtering happens before payload policy/redaction; application retries are unchanged.
  * Applies the payload policy (`PromptOnSDK.Payload`): `opts[:policy]` (the Prompt's
    `payload_policy`) or the current prompt document's policy for that Prompt, else
    `config.payload_defaults`.
  * With `mode: :test`, sends `{:prompton_log, log}` to the **calling process** instead of
    the Buffer (`PromptOnSDK.Test.assert_logged/1`).
  * If the Buffer is not running, drops the item and warns (once per minute).
  """
  @spec log(map(), keyword()) :: :ok
  def log(gen, opts \\ []) do
    config = Config.get()
    gen = gen |> deep_stringify() |> put_defaults() |> strip_retired_log_refs()

    if closed_transport_log?(gen) do
      :ok
    else
      policy = Keyword.get(opts, :policy) || snapshot_policy(gen["prompt_key"])
      gen = gen |> Payload.apply(policy, config) |> strip_retired_log_refs()
      dispatch(:logs, {:prompton_log, gen}, gen, config)
    end
  rescue
    e ->
      Logger.warning("[PromptOn] log/1 dropped a log: #{Exception.message(e)}")
      :ok
  catch
    kind, value ->
      Logger.warning("[PromptOn] log/1 dropped a log: #{inspect({kind, value})}")
      :ok
  end

  defp closed_transport_log?(%{
         "status" => status,
         "error" => %{"kind" => kind, "message" => message}
       })
       when status in [:error, "error"] and kind in [:transport, "transport"] do
    message in [
      "%Req.TransportError{reason: :closed}",
      "failed to send request: %Req.TransportError{reason: :closed}"
    ]
  end

  defp closed_transport_log?(_gen), do: false

  defp strip_retired_log_refs(gen) do
    Map.drop(gen, ["deployment_id", "prompt_version_id", "model_id"])
  end

  @event_kinds ~w(tool_attempt completion)
  @event_statuses ~w(started ok error denied cancelled timeout missing incomplete)

  @doc """
  Submits trace events for monitored tool attempts or completion outcomes.

  Events are normalized once before retrying: missing `event_id`, `observed_at`, and `sdk` are
  filled by the SDK, then the exact event maps are either enqueued on the buffer (`sync: false`,
  the default) or posted immediately (`sync: true`). The SDK only records the events supplied by
  the application; it never calls customer tools or infers tool attempts from model `tool_calls`.

  Required event fields after defaults are `trace_id`, `event_kind`, `status`, and `observed_at`.
  `event_kind` must be `"tool_attempt"` or `"completion"`; `status` must be one of
  `"started"`, `"ok"`, `"error"`, `"denied"`, `"cancelled"`, `"timeout"`, `"missing"`, or
  `"incomplete"`. A single call accepts at most 500 events.

  With `sync: true`, returns the server response (including any `rejected` evidence). With
  `mode: :test`, sends `{:prompton_events, events}` to the calling process.

  Error completion events containing the same closed Req connection message filtered by `log/2`
  are omitted, also allowing the application prefix `failed to call LLM: `. If all events are
  filtered, returns `:ok` asynchronously or a zero-accepted acknowledgement synchronously,
  without sending a request. Other events retain their IDs and order.
  """
  @spec log_events(map() | [map()], keyword()) ::
          :ok | {:ok, PromptOnSDK.Client.post_response()} | {:error, term()}
  def log_events(events, opts \\ []) do
    config = Config.get()

    with {:ok, events} <- normalize_events(events) do
      submit_events(config, Enum.reject(events, &closed_transport_completion?/1), opts)
    end
  rescue
    e ->
      Logger.warning("[PromptOn] log_events/2 dropped events: #{Exception.message(e)}")
      {:error, :invalid_events}
  catch
    kind, value ->
      Logger.warning("[PromptOn] log_events/2 dropped events: #{inspect({kind, value})}")
      {:error, :invalid_events}
  end

  defp closed_transport_completion?(%{
         "event_kind" => "completion",
         "status" => "error",
         "completion_output" => message
       }) do
    message in [
      "%Req.TransportError{reason: :closed}",
      "failed to send request: %Req.TransportError{reason: :closed}",
      "failed to call LLM: failed to send request: %Req.TransportError{reason: :closed}"
    ]
  end

  defp closed_transport_completion?(_event), do: false

  defp submit_events(_config, [], opts) do
    if Keyword.get(opts, :sync, false),
      do: {:ok, accepted_events_response([])},
      else: :ok
  end

  defp submit_events(%{mode: :test}, events, opts) do
    send(self(), {:prompton_events, events})

    if Keyword.get(opts, :sync, false),
      do: {:ok, accepted_events_response(events)},
      else: :ok
  end

  defp submit_events(config, events, opts) do
    if Keyword.get(opts, :sync, false) do
      post_events_now(config, events, Keyword.get(opts, :timeout, 5_000))
    else
      Enum.each(events, &dispatch(:events, {:prompton_event, &1}, &1, config))
      :ok
    end
  end

  @doc """
  One feedback item (§6.5: `log_id`★, `kind`★, `value`, `comment`, `end_user_ref`,
  `occurred_at`, `evaluator` (kind "score")).
  Enqueued asynchronously, never raises. With `mode: :test`, sends `{:prompton_feedback, map}` to
  the calling process.
  """
  @spec feedback(map()) :: :ok
  def feedback(map) do
    config = Config.get()

    item =
      map
      |> deep_stringify()
      |> Map.put_new_lazy("occurred_at", fn -> DateTime.to_iso8601(DateTime.utc_now()) end)

    if is_nil(item["log_id"]) or is_nil(item["kind"]) do
      Logger.warning("[PromptOn] feedback/1 dropped: log_id and kind are required")
      :ok
    else
      item = hash_feedback_user(item, config)
      dispatch(:feedback, {:prompton_feedback, item}, item, config)
    end
  rescue
    e ->
      Logger.warning("[PromptOn] feedback/1 dropped: #{Exception.message(e)}")
      :ok
  end

  defp normalize_events(event) when is_map(event), do: normalize_events([event])

  defp normalize_events(events) when is_list(events) do
    cond do
      events == [] -> {:error, :empty_events}
      length(events) > 500 -> {:error, {:too_many_events, length(events)}}
      true -> normalize_event_list(events)
    end
  end

  defp normalize_events(_events), do: {:error, :invalid_events}

  defp normalize_event_list(events) do
    events
    |> Enum.with_index(1)
    |> Enum.reduce_while({:ok, []}, &normalize_event_item/2)
    |> finalize_event_list()
  end

  defp normalize_event_item({event, index}, {:ok, acc}) do
    case normalize_event(event) do
      {:ok, event} -> {:cont, {:ok, [event | acc]}}
      {:error, reason} -> {:halt, {:error, {:invalid_event, index, reason}}}
    end
  end

  defp finalize_event_list({:ok, normalized}), do: {:ok, Enum.reverse(normalized)}
  defp finalize_event_list(error), do: error

  defp normalize_event(event) when is_map(event) and not is_struct(event) do
    event =
      event
      |> normalize_event_keys()
      |> Map.put_new_lazy("event_id", &UUIDv7.generate/0)
      |> Map.put_new_lazy("observed_at", fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
      |> Map.put_new("sdk", %{"name" => "prompton_sdk", "version" => @version})
      |> normalize_event_times()

    cond do
      not string_present?(event["event_id"]) ->
        {:error, :event_id_required}

      not string_present?(event["trace_id"]) ->
        {:error, :trace_id_required}

      event["event_kind"] not in @event_kinds ->
        {:error, :invalid_event_kind}

      event["status"] not in @event_statuses ->
        {:error, :invalid_status}

      not string_present?(event["observed_at"]) ->
        {:error, :observed_at_required}

      not Decisions.json?(event) ->
        {:error, :invalid_json}

      true ->
        {:ok, event}
    end
  end

  defp normalize_event(_event), do: {:error, :invalid_event}

  defp normalize_event_keys(event) do
    event
    |> Decisions.normalize()
    |> Map.update("event_kind", nil, &to_event_string/1)
    |> Map.update("status", nil, &to_event_string/1)
  end

  defp normalize_event_times(event) do
    Enum.reduce(["observed_at", "started_at", "finished_at"], event, fn key, acc ->
      case Map.get(acc, key) do
        %DateTime{} = datetime -> Map.put(acc, key, DateTime.to_iso8601(datetime))
        %NaiveDateTime{} = datetime -> Map.put(acc, key, NaiveDateTime.to_iso8601(datetime))
        value -> Map.put(acc, key, value)
      end
    end)
  end

  defp post_events_now(config, events, timeout) do
    config = %{config | http: Keyword.put(config.http, :receive_timeout, timeout)}

    case config.client.post_events(config, events) do
      {:ok, %{status: status} = response} when status in 200..299 -> {:ok, response}
      {:ok, %{status: status, body: body}} -> {:error, {:http_error, status, body}}
      {:error, reason} -> {:error, reason}
    end
  end

  defp accepted_events_response(events) do
    %{
      status: 202,
      body: %{
        "accepted" => 0,
        "duplicates" => 0,
        "rejected" => [],
        "events" => %{"accepted" => length(events), "duplicates" => 0, "rejected" => []}
      },
      headers: %{}
    }
  end

  defp to_event_string(value) when is_atom(value), do: Atom.to_string(value)
  defp to_event_string(value), do: value

  defp string_present?(value), do: is_binary(value) and String.trim(value) != ""

  defp hash_feedback_user(%{"end_user_ref" => ref} = item, %{hash_end_user: true})
       when not is_nil(ref) do
    Map.put(item, "end_user_ref", Payload.sha256_hex(to_string(ref)))
  end

  defp hash_feedback_user(item, _config), do: item

  defp dispatch(_lane, message, _item, %{mode: :test}) do
    send(self(), message)
    :ok
  end

  defp dispatch(lane, _message, item, _config) do
    case Buffer.enqueue(lane, item) do
      :ok ->
        :ok

      {:error, :not_running} ->
        warn_no_buffer(lane)

        PromptOnSDK.Telemetry.execute(PromptOnSDK.Telemetry.log_dropped(), %{count: 1}, %{
          reason: :no_buffer,
          lane: lane
        })

        :ok
    end
  end

  defp to_key(key) when is_binary(key), do: key
  defp to_key(key) when is_atom(key) and not is_nil(key), do: Atom.to_string(key)
  defp to_key(_), do: nil

  defp warn_no_buffer(lane) do
    now = System.monotonic_time(:millisecond)
    last = :persistent_term.get(@no_buffer_warn_key, nil)

    if is_nil(last) or now - last >= @warn_interval do
      :persistent_term.put(@no_buffer_warn_key, now)

      Logger.warning(
        "[PromptOn] #{lane} dropped: PromptOnSDK.Buffer is not running (add {PromptOnSDK, []} to your supervision tree)"
      )
    end
  end

  defp put_defaults(gen) do
    gen
    |> Map.put_new_lazy("id", &UUIDv7.generate/0)
    |> Map.put_new_lazy("started_at", fn -> DateTime.to_iso8601(DateTime.utc_now()) end)
    |> Map.put_new("sdk", %{"name" => "prompton_sdk", "version" => @version})
  end

  defp snapshot_policy(nil), do: nil

  defp snapshot_policy(prompt_key) do
    case Store.get() do
      nil -> nil
      entry -> get_in(entry.data.prompts, [to_string(prompt_key), :payload_policy])
    end
  end

  # Recursively normalizes atom keys to strings (structs excluded). Values are left untouched.
  defp deep_stringify(%{__struct__: _} = struct), do: struct

  defp deep_stringify(map) when is_map(map) do
    Map.new(map, fn {k, v} -> {stringify_key(k), deep_stringify(v)} end)
  end

  defp deep_stringify(list) when is_list(list), do: Enum.map(list, &deep_stringify/1)
  defp deep_stringify(other), do: other

  defp stringify_key(k) when is_binary(k), do: k
  defp stringify_key(k) when is_atom(k), do: Atom.to_string(k)
  defp stringify_key(k), do: to_string(k)

  # ---------------------------------------------------------------------------
  # prompt document

  @doc """
  `%{etag, last_modified, source, fetched_at, stale?, age_seconds}`. Without a prompt document:
  `source: :none, stale?: true`.
  """
  @spec prompt_document_info() :: map()
  def prompt_document_info, do: Snapshot.info()

  @doc """
  Synchronous local reload in `:offline`, a no-op in `:test`, and a no-bulk no-op in `:live`.
  Runtime remote config refreshes are per prompt contract; use `refresh_prompt_document/2`.
  """
  @spec refresh_prompt_document() :: :ok | {:error, term()}
  def refresh_prompt_document, do: Snapshot.refresh_prompt_document()

  @doc """
  Demand-refresh one prompt contract (`opts`: `contract:`, default `1`), subject to the same
  10-second attempt gate and 1-second fetch budget as `prompt/2`.
  """
  @spec refresh_prompt_document(String.t() | atom(), keyword()) :: :ok | {:error, term()}
  def refresh_prompt_document(prompt_key, opts \\ []) do
    with {:ok, contract} <- Resolver.contract(opts) do
      Snapshot.ensure_prompt(prompt_key, contract)
    end
  end
end
