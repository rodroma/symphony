defmodule SymphonyElixir.Claude.MessageBuilder do
  @moduledoc """
  Constructs request bodies for the Claude Messages API.
  """

  @claude_api_version "2023-06-01"

  @doc """
  Build HTTP headers for Claude API requests.
  """
  @spec api_headers(String.t()) :: [{String.t(), String.t()}]
  def api_headers(api_key) do
    [
      {"x-api-key", api_key},
      {"anthropic-version", @claude_api_version},
      {"content-type", "application/json"}
    ]
  end

  @doc """
  Build a streaming Messages API request body.

  Options:
    - :model (required) - e.g. "claude-sonnet-4-6"
    - :max_tokens (required) - e.g. 16_384
    - :system_prompt (required) - string
    - :messages (required) - list of message maps
    - :tools (optional) - list of tool definition maps
    - :thinking (optional) - map like %{"type" => "adaptive", "effort" => "high"}
  """
  @spec build_request(keyword()) :: map()
  def build_request(opts) do
    model = Keyword.fetch!(opts, :model)
    max_tokens = Keyword.fetch!(opts, :max_tokens)
    system_prompt = Keyword.fetch!(opts, :system_prompt)
    messages = Keyword.fetch!(opts, :messages)
    tools = Keyword.get(opts, :tools, [])
    thinking = Keyword.get(opts, :thinking)

    base = %{
      "model" => model,
      "max_tokens" => max_tokens,
      "stream" => true,
      "system" => build_system(system_prompt),
      "messages" => messages
    }

    base
    |> maybe_put_tools(tools, thinking)
    |> maybe_put_thinking(thinking)
  end

  @doc """
  Build a user message containing a text prompt.
  """
  @spec user_message(String.t()) :: map()
  def user_message(text) do
    %{"role" => "user", "content" => [%{"type" => "text", "text" => text}]}
  end

  @doc """
  Build a user message containing tool results.
  Tool results must come before any text blocks in the content array.
  """
  @spec tool_results_message([map()]) :: map()
  def tool_results_message(results) do
    %{"role" => "user", "content" => results}
  end

  @doc """
  Build a single tool_result content block.
  """
  @spec tool_result(String.t(), String.t(), boolean()) :: map()
  def tool_result(tool_use_id, content, is_error \\ false) do
    %{
      "type" => "tool_result",
      "tool_use_id" => tool_use_id,
      "content" => content,
      "is_error" => is_error
    }
  end

  defp build_system(system_prompt) do
    [
      %{
        "type" => "text",
        "text" => system_prompt,
        "cache_control" => %{"type" => "ephemeral"}
      }
    ]
  end

  defp maybe_put_tools(body, [], _thinking), do: body

  defp maybe_put_tools(body, tools, _thinking) when is_list(tools) do
    tools_with_cache = add_cache_control_to_last(tools)

    body
    |> Map.put("tools", tools_with_cache)
    |> Map.put("tool_choice", %{"type" => "auto"})
  end

  defp maybe_put_thinking(body, nil), do: body

  defp maybe_put_thinking(body, thinking) when is_map(thinking) do
    Map.put(body, "thinking", sanitize_thinking(thinking))
  end

  # The Claude API is strict about extra keys in the thinking object.
  # Only pass through parameters the API accepts for each type.
  defp sanitize_thinking(%{"type" => "enabled"} = t), do: Map.take(t, ["type", "budget_tokens"])
  defp sanitize_thinking(%{"type" => _} = t), do: Map.take(t, ["type"])

  defp add_cache_control_to_last([]), do: []

  defp add_cache_control_to_last(tools) when is_list(tools) do
    {head, [last]} = Enum.split(tools, length(tools) - 1)
    head ++ [Map.put(last, "cache_control", %{"type" => "ephemeral"})]
  end
end
