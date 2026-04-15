defmodule SymphonyElixir.Claude.SSEClient do
  @moduledoc """
  Streaming HTTP client for the Claude Messages API using Server-Sent Events.
  """

  require Logger

  @claude_messages_url "https://api.anthropic.com/v1/messages"
  @default_receive_timeout 3_600_000

  @type sse_event :: %{
          event_type: String.t() | nil,
          data: map()
        }

  @type on_event :: (sse_event() -> :ok)

  @doc """
  Make a streaming POST request to the Claude Messages API.

  Returns the complete list of parsed SSE events on success.
  Calls `on_event` callback for each event as it arrives (for progress reporting).

  Options:
    - :url (optional) - override API URL (useful for testing)
    - :on_event (optional) - callback called on each SSE event
    - :receive_timeout (optional) - timeout in ms (default: 3_600_000)
  """
  @spec stream(map(), [{String.t(), String.t()}], keyword()) ::
          {:ok, [sse_event()]} | {:error, term()}
  def stream(request_body, headers, opts \\ []) do
    url = Keyword.get(opts, :url, @claude_messages_url)
    timeout = Keyword.get(opts, :receive_timeout, @default_receive_timeout)
    on_event = Keyword.get(opts, :on_event, fn _ -> :ok end)

    acc_key = {__MODULE__, :sse_acc, make_ref()}
    Process.put(acc_key, {[], "", ""})

    result =
      Req.post(url,
        headers: headers,
        json: request_body,
        receive_timeout: timeout,
        into: fn {:data, chunk}, {req, resp} ->
          {events, buffer, raw} = Process.get(acc_key)
          {new_events, new_buffer} = parse_sse_chunk(buffer <> chunk)
          Enum.each(new_events, on_event)
          Process.put(acc_key, {events ++ new_events, new_buffer, raw <> chunk})
          {:cont, {req, resp}}
        end
      )

    {events, _buffer, raw_body} = Process.delete(acc_key)

    case result do
      {:ok, %Req.Response{status: status}} when status in 200..299 ->
        {:ok, events}

      {:ok, %Req.Response{status: status}} ->
        Logger.warning("Claude API returned HTTP #{status}: #{raw_body}")
        {:error, {:http_error, status, raw_body}}

      {:error, reason} ->
        Logger.error("Claude API request failed: #{inspect(reason)}")
        {:error, reason}
    end
  end

  @doc """
  Reconstruct a complete Claude API response from a list of SSE events.

  Accumulates content blocks from deltas, extracts stop_reason and usage.
  Returns a map shaped like a non-streaming Messages API response.
  """
  @spec reconstruct_response([sse_event()]) :: {:ok, map()} | {:error, term()}
  def reconstruct_response(events) do
    initial_state = %{
      id: nil,
      model: nil,
      stop_reason: nil,
      usage: %{},
      blocks: %{}
    }

    state = Enum.reduce(events, initial_state, &apply_event/2)

    content =
      state.blocks
      |> Enum.sort_by(fn {index, _block} -> index end)
      |> Enum.map(fn {_index, block} -> finalize_block(block) end)

    response = %{
      "id" => state.id,
      "model" => state.model,
      "role" => "assistant",
      "stop_reason" => state.stop_reason,
      "content" => content,
      "usage" => state.usage
    }

    {:ok, response}
  end

  # ---------------------------------------------------------------------------
  # SSE parsing
  # ---------------------------------------------------------------------------

  # Parse a binary chunk and return {list_of_complete_events, leftover_buffer}.
  # The buffer holds any partial line that hasn't ended with \n yet.
  @spec parse_sse_chunk(binary()) :: {[sse_event()], binary()}
  defp parse_sse_chunk(data) when is_binary(data) do
    # Split on \n, keeping partial last segment in the buffer
    lines = String.split(data, "\n")

    case lines do
      [] ->
        {[], ""}

      [single] ->
        # No newline found — entire input is a partial line
        {[], single}

      _ ->
        # All but the last are complete lines; the last may be empty (if data
        # ended with \n) or a partial line fragment.
        {complete_lines, [tail]} = Enum.split(lines, length(lines) - 1)
        {events, _} = process_lines(complete_lines, nil, nil, [])
        {events, tail}
    end
  end

  # Process a list of complete lines through the SSE state machine.
  # Returns {events, {current_event_type, current_data_parts}}.
  defp process_lines(lines, current_event_type, current_data_parts, acc_events) do
    Enum.reduce(lines, {acc_events, current_event_type, current_data_parts}, fn line,
                                                                                 {events,
                                                                                  evt_type,
                                                                                  data_parts} ->
      cond do
        # Comment line — ignore
        String.starts_with?(line, ":") ->
          {events, evt_type, data_parts}

        # Blank line — dispatch current event if we have data
        line == "" ->
          case data_parts do
            nil ->
              {events, nil, nil}

            [] ->
              {events, nil, nil}

            parts ->
              raw_data = Enum.join(parts, "\n")

              case Jason.decode(raw_data) do
                {:ok, decoded} ->
                  event = %{event_type: evt_type, data: decoded}
                  {events ++ [event], nil, nil}

                {:error, reason} ->
                  Logger.warning("Failed to decode SSE data JSON: #{inspect(reason)} raw=#{inspect(raw_data)}")
                  {events, nil, nil}
              end
          end

        # event: field
        String.starts_with?(line, "event:") ->
          value = line |> String.slice(6..-1//1) |> String.trim_leading()
          {events, value, data_parts}

        # data: field
        String.starts_with?(line, "data:") ->
          value = line |> String.slice(5..-1//1) |> String.trim_leading()

          new_parts =
            case data_parts do
              nil -> [value]
              existing -> existing ++ [value]
            end

          {events, evt_type, new_parts}

        # Other field names (id:, retry:) — ignore
        true ->
          {events, evt_type, data_parts}
      end
    end)
    |> then(fn {events, evt_type, data_parts} -> {events, {evt_type, data_parts}} end)
  end

  # ---------------------------------------------------------------------------
  # Response reconstruction
  # ---------------------------------------------------------------------------

  defp apply_event(%{event_type: "message_start", data: data}, state) do
    message = Map.get(data, "message", %{})

    %{
      state
      | id: Map.get(message, "id"),
        model: Map.get(message, "model"),
        usage: Map.get(message, "usage", %{})
    }
  end

  defp apply_event(%{event_type: "content_block_start", data: data}, state) do
    index = Map.fetch!(data, "index")
    block = Map.get(data, "content_block", %{})
    %{state | blocks: Map.put(state.blocks, index, block)}
  end

  defp apply_event(%{event_type: "content_block_delta", data: data}, state) do
    index = Map.fetch!(data, "index")
    delta = Map.get(data, "delta", %{})

    updated_blocks =
      Map.update(state.blocks, index, %{}, fn block ->
        apply_delta(block, delta)
      end)

    %{state | blocks: updated_blocks}
  end

  defp apply_event(%{event_type: "content_block_stop"}, state), do: state

  defp apply_event(%{event_type: "message_delta", data: data}, state) do
    delta = Map.get(data, "delta", %{})
    stop_reason = Map.get(delta, "stop_reason")

    final_usage =
      case Map.get(data, "usage") do
        nil -> state.usage
        usage -> Map.merge(state.usage, usage)
      end

    %{state | stop_reason: stop_reason, usage: final_usage}
  end

  defp apply_event(%{event_type: "message_stop"}, state), do: state

  defp apply_event(%{event_type: type}, state) do
    Logger.debug("SSEClient ignoring unknown event type: #{inspect(type)}")
    state
  end

  defp apply_delta(%{"type" => "text"} = block, %{"type" => "text_delta", "text" => text}) do
    Map.update(block, "text", text, &(&1 <> text))
  end

  defp apply_delta(
         %{"type" => "tool_use"} = block,
         %{"type" => "input_json_delta", "partial_json" => partial}
       ) do
    Map.update(block, "_input_json", partial, &(&1 <> partial))
  end

  defp apply_delta(%{"type" => "thinking"} = block, %{"type" => "thinking_delta", "thinking" => thinking}) do
    Map.update(block, "thinking", thinking, &(&1 <> thinking))
  end

  defp apply_delta(%{"type" => "thinking"} = block, %{"type" => "signature_delta", "signature" => sig}) do
    Map.put(block, "signature", sig)
  end

  defp apply_delta(block, delta) do
    Logger.debug("SSEClient: unhandled delta type #{inspect(Map.get(delta, "type"))} for block type #{inspect(Map.get(block, "type"))}")
    block
  end

  defp finalize_block(%{"type" => "tool_use"} = block) do
    raw_json = Map.get(block, "_input_json", "")
    input = decode_tool_input(raw_json)
    block |> Map.delete("_input_json") |> Map.put("input", input)
  end

  defp finalize_block(block), do: block

  defp decode_tool_input(""), do: %{}

  defp decode_tool_input(raw_json) when is_binary(raw_json) do
    case Jason.decode(raw_json) do
      {:ok, decoded} ->
        decoded

      {:error, reason} ->
        Logger.warning("Failed to decode tool_use input JSON: #{inspect(reason)}")
        %{}
    end
  end
end
