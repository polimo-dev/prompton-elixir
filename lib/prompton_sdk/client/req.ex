defmodule PromptOnSDK.Client.Req do
  @moduledoc """
  Default implementation of `PromptOnSDK.Client`, based on `Req`.

  * Bearer auth (`api_key`), `Accept: application/json`, `retry: false`, timeout from
    `config.http[:receive_timeout]` (default 5 seconds). The
    remaining keys of `config.http` (including `plug:`) are passed to Req as they are.
  * Runtime prompt resolution uses `GET /prompts/:key?environment=<slug>&contract=<n>`, sends
    per-contract `If-None-Match`, and does **not decode the body**
    (`decode_body: false`): the ETag is a hash of the body bytes, so the raw body is stored in the
    SDK cache unchanged. `fetch_prompts/3` remains available for explicit bundle export by
    reading the lightweight prompt discovery list.
  * `POST /logs?environment=<slug>` sends generation logs as `{"logs": [...]}` and trace
    events as `{"logs": [], "events": [...]}`. `POST /feedback` sends `{"feedback": [...]}` JSON.
  """

  @behaviour PromptOnSDK.Client

  alias PromptOnSDK.Config

  @impl true
  def fetch_prompt(%{} = config, prompt_key, etag, opts \\ []) do
    path = "/prompts/#{encode_path_segment(prompt_key)}"
    get_prompts(config, path, [contract: Keyword.get(opts, :contract, 1)], etag, opts)
  end

  @impl true
  def fetch_prompts(%{} = config, etag, opts \\ []) do
    get_prompts(config, "/prompts", [], etag, opts)
  end

  defp get_prompts(%{} = config, path, query, etag, opts) do
    headers = if etag, do: [{"if-none-match", etag}], else: []

    req_opts =
      [
        url: path,
        params:
          [environment: Map.get(config, :environment) || Config.default_environment()] ++ query,
        headers: headers,
        decode_body: false
      ]
      |> Keyword.merge(Keyword.take(opts, [:receive_timeout, :connect_options]))
      |> Keyword.put(:retry, false)

    case Req.get(base(config), req_opts) do
      {:ok, %Req.Response{status: 200} = resp} ->
        {:ok,
         %{
           status: 200,
           body: resp.body,
           etag: header(resp, "etag"),
           last_modified: header(resp, "last-modified")
         }}

      {:ok, %Req.Response{status: 304}} ->
        {:ok, %{status: 304}}

      {:ok, %Req.Response{status: status, body: body}} ->
        {:ok, %{status: status, body: body}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @impl true
  def post_logs(config, items), do: post_logs_envelope(config, %{"logs" => items})

  @impl true
  def post_feedback(config, items), do: post(config, "/feedback", %{"feedback" => items})

  @impl true
  def post_events(config, items),
    do: post_logs_envelope(config, %{"logs" => [], "events" => items})

  defp post_logs_envelope(config, body) do
    post(config, "/logs", body,
      params: [environment: Map.get(config, :environment) || Config.default_environment()]
    )
  end

  defp post(config, path, body, opts \\ []) do
    case Req.post(base(config), Keyword.merge([url: path, json: body], opts)) do
      {:ok, %Req.Response{status: status, body: body, headers: headers}} ->
        {:ok, %{status: status, body: body, headers: flatten_headers(headers)}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc false
  @spec base(Config.t()) :: Req.Request.t()
  def base(config) do
    base_url = config.base_url || raise ArgumentError, "prompton_sdk base_url is not configured"

    opts =
      [
        base_url: base_url,
        headers: [{"accept", "application/json"}, {"user-agent", user_agent()}]
      ]
      |> Keyword.merge(config.http)
      |> Keyword.put(:retry, false)

    opts = if config.api_key, do: Keyword.put(opts, :auth, {:bearer, config.api_key}), else: opts

    Req.new(opts)
  end

  defp header(resp, name) do
    case Req.Response.get_header(resp, name) do
      [value | _] -> value
      _ -> nil
    end
  end

  defp flatten_headers(headers) when is_map(headers) do
    Map.new(headers, fn
      {k, [v | _]} -> {String.downcase(to_string(k)), v}
      {k, v} -> {String.downcase(to_string(k)), to_string(v)}
    end)
  end

  defp flatten_headers(headers) when is_list(headers) do
    Map.new(headers, fn {k, v} -> {String.downcase(to_string(k)), to_string(v)} end)
  end

  defp user_agent, do: "prompton_sdk/#{PromptOnSDK.version()}"

  defp encode_path_segment(value) do
    value
    |> to_string()
    |> URI.encode(&URI.char_unreserved?/1)
  end
end
