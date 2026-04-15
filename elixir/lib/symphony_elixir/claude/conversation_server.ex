defmodule SymphonyElixir.Claude.ConversationServer do
  @moduledoc """
  GenServer that drives the Claude Messages API tool-use loop for a single
  issue/agent run. Replaces Codex's AppServer as the core conversation engine.

  One instance is created per agent run. It holds the full conversation history
  across multiple `run_turn/4` calls, providing continuity that Codex achieved
  via thread IDs.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.Config
  alias SymphonyElixir.Claude.{MessageBuilder, SSEClient, ToolHandler}

  @conversation_file ".symphony_conversation.json"

  @system_prompt """
  You are a coding agent working on software engineering tasks described in Linear issues. \
  Use the provided tools to read and write files, execute bash commands, and interact with \
  Linear to update issue status, post comments, and track progress. \
  Work methodically: understand the task, explore the codebase, implement changes, \
  verify with tests, and report results via Linear.
  """

  # ---- Public API -----------------------------------------------------------

  @doc """
  Start a linked GenServer for a conversation.

  Options:
    - `:workspace` (required) — absolute path to the workspace directory
    - `:worker_host` (optional) — SSH host for remote tool execution
    - `:on_message` (optional) — callback `fn(map()) -> :ok` for progress events
  """
  @spec start(Path.t(), keyword()) :: {:ok, pid()} | {:error, term()}
  def start(workspace, opts \\ []) do
    GenServer.start_link(__MODULE__, {workspace, opts})
  end

  @doc """
  Run a single conversation turn. May make multiple Claude API round-trips
  internally when tool use is required. Blocks until the turn completes or
  an error occurs.

  The `prompt` is appended as a user message. The `issue` map is used only for
  logging context (fields `:identifier` and `:id` are used when present).

  Options:
    - `:on_message` — callback override for this turn only
  """
  @spec run_turn(pid(), String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def run_turn(server, prompt, issue, opts \\ []) do
    timeout = GenServer.call(server, :get_turn_timeout)
    GenServer.call(server, {:run_turn, prompt, issue, opts}, timeout + 5_000)
  end

  @doc """
  Stop the conversation server.
  """
  @spec stop(pid()) :: :ok
  def stop(server) do
    GenServer.stop(server, :normal)
  end

  # ---- GenServer callbacks --------------------------------------------------

  @impl GenServer
  def init({workspace, opts}) do
    claude = Config.claude_settings!()

    conversation_id = generate_conversation_id()

    on_message =
      case Keyword.get(opts, :on_message) do
        nil -> &default_on_message/1
        f when is_function(f, 1) -> f
      end

    state = %{
      workspace: workspace,
      worker_host: Keyword.get(opts, :worker_host),
      model: claude.model,
      api_key: claude.api_key,
      max_tokens: claude.max_tokens,
      system_prompt: @system_prompt,
      tool_definitions: ToolHandler.tool_definitions(),
      messages: [],
      cumulative_usage: %{
        input_tokens: 0,
        output_tokens: 0,
        total_tokens: 0,
        cache_creation_input_tokens: 0,
        cache_read_input_tokens: 0
      },
      thinking: claude.thinking,
      turn_timeout_ms: claude.turn_timeout_ms,
      stall_timeout_ms: claude.stall_timeout_ms,
      on_message: on_message,
      conversation_id: conversation_id,
      turn_number: 0,
      metadata: %{}
    }

    Logger.info("ConversationServer started conversation_id=#{conversation_id} workspace=#{workspace}")

    {:ok, state}
  end

  @impl GenServer
  def handle_call(:get_turn_timeout, _from, state) do
    {:reply, state.turn_timeout_ms, state}
  end

  def handle_call({:run_turn, prompt, issue, opts}, _from, state) do
    # Allow per-turn on_message override; fall back to server-level callback.
    on_message =
      case Keyword.get(opts, :on_message) do
        nil -> state.on_message
        f when is_function(f, 1) -> f
      end

    turn_number = state.turn_number + 1
    session_id = "#{state.conversation_id}-turn-#{turn_number}"

    Logger.info("ConversationServer starting turn #{turn_number} session_id=#{session_id} #{issue_context(issue)}")

    state_with_turn = %{state | turn_number: turn_number}

    emit_event(state_with_turn, on_message, :session_started, %{session_id: session_id})

    # Append the incoming user prompt to conversation history.
    user_msg = MessageBuilder.user_message(prompt)
    state_with_prompt = update_in(state_with_turn.messages, &(&1 ++ [user_msg]))

    case run_tool_use_loop(state_with_prompt, on_message, session_id, issue, 0) do
      {:ok, result, new_state} ->
        Logger.info("ConversationServer turn completed session_id=#{session_id} #{issue_context(issue)}")
        emit_event(new_state, on_message, :turn_completed, %{})

        {:reply, {:ok, Map.put(result, :session_id, session_id)}, new_state}

      {:error, reason, new_state} ->
        Logger.warning("ConversationServer turn failed session_id=#{session_id} #{issue_context(issue)}: #{inspect(reason)}")
        emit_event(new_state, on_message, :turn_failed, %{reason: reason})

        {:reply, {:error, reason}, new_state}
    end
  end

  # ---- Tool-use loop --------------------------------------------------------

  @max_tool_use_rounds 200

  # Drives the API round-trip loop until a terminal stop_reason is reached.
  # Returns {:ok, result_map, updated_state} or {:error, reason, updated_state}.
  defp run_tool_use_loop(state, _on_message, session_id, _issue, round)
       when round >= @max_tool_use_rounds do
    Logger.warning("ConversationServer hit max tool-use rounds (#{@max_tool_use_rounds}) session_id=#{session_id}")
    {:error, :max_tool_use_rounds, state}
  end

  defp run_tool_use_loop(state, on_message, session_id, issue, round) do
    Logger.info("ConversationServer API round #{round} session_id=#{session_id} messages=#{length(state.messages)}")

    request =
      MessageBuilder.build_request(
        model: state.model,
        max_tokens: state.max_tokens,
        system_prompt: state.system_prompt,
        messages: state.messages,
        tools: state.tool_definitions,
        thinking: state.thinking
      )

    headers = MessageBuilder.api_headers(state.api_key)

    sse_opts = [
      receive_timeout: state.turn_timeout_ms,
      on_event: fn _event ->
        emit_event(state, on_message, :streaming_progress, %{})
      end
    ]

    case SSEClient.stream(request, headers, sse_opts) do
      {:ok, events} ->
        # reconstruct_response/1 always returns {:ok, map()} per its implementation.
        {:ok, response} = SSEClient.reconstruct_response(events)
        handle_response(response, state, on_message, session_id, issue, round)

      {:error, reason} ->
        Logger.error("ConversationServer SSE stream failed: #{inspect(reason)}")
        {:error, reason, state}
    end
  end

  # Process a reconstructed response and decide what to do next.
  defp handle_response(response, state, on_message, session_id, issue, round) do
    # Append the assistant response to conversation history.
    assistant_msg = %{
      "role" => "assistant",
      "content" => response["content"]
    }

    state_with_response = update_in(state.messages, &(&1 ++ [assistant_msg]))

    # Accumulate usage.
    state_with_usage = accumulate_usage(state_with_response, response["usage"])

    # Emit API request completed event.
    emit_event(state_with_usage, on_message, :api_request_completed, %{
      stop_reason: response["stop_reason"]
    })

    case response["stop_reason"] do
      "end_turn" ->
        result = %{
          result: extract_text_result(response),
          stop_reason: "end_turn",
          usage: state_with_usage.cumulative_usage
        }

        {:ok, result, state_with_usage}

      "tool_use" ->
        handle_tool_use(response, state_with_usage, on_message, session_id, issue, round)

      "max_tokens" ->
        Logger.warning("ConversationServer hit max_tokens limit session_id=#{session_id}")
        {:error, :max_tokens, state_with_usage}

      other ->
        Logger.warning("ConversationServer unexpected stop_reason=#{inspect(other)} session_id=#{session_id}")
        {:error, {:unexpected_stop_reason, other}, state_with_usage}
    end
  end

  # Execute all tool_use blocks in parallel, build tool results message, and
  # continue the loop.
  defp handle_tool_use(response, state, on_message, session_id, issue, round) do
    tool_use_blocks =
      response["content"]
      |> Enum.filter(fn block -> block["type"] == "tool_use" end)

    Logger.info("ConversationServer executing #{length(tool_use_blocks)} tool(s) session_id=#{session_id}")

    # Execute all tools in parallel.
    tasks =
      Enum.map(tool_use_blocks, fn block ->
        Task.async(fn ->
          Logger.info("ConversationServer executing tool=#{block["name"]} session_id=#{session_id}")

          ToolHandler.execute(block["name"], block["input"],
            workspace: state.workspace,
            worker_host: state.worker_host
          )
        end)
      end)

    results = Task.yield_many(tasks, timeout: 120_000)

    tool_results =
      [tool_use_blocks, results]
      |> Enum.zip()
      |> Enum.map(fn {block, {_task, result}} ->
        tool_name = block["name"]
        emit_event(state, on_message, :tool_call_completed, %{tool_name: tool_name})

        case result do
          {:ok, tool_result} ->
            MessageBuilder.tool_result(block["id"], tool_result.content, tool_result.is_error)

          {:exit, reason} ->
            Logger.error("ConversationServer tool crashed tool=#{tool_name} reason=#{inspect(reason)}")
            MessageBuilder.tool_result(block["id"], "Tool execution failed: #{inspect(reason)}", true)

          nil ->
            Logger.error("ConversationServer tool timed out tool=#{tool_name}")
            MessageBuilder.tool_result(block["id"], "Tool execution timed out after 120s", true)
        end
      end)

    # Append tool results as a user message and continue the loop.
    tool_results_msg = MessageBuilder.tool_results_message(tool_results)
    state_with_tool_results = update_in(state.messages, &(&1 ++ [tool_results_msg]))

    run_tool_use_loop(state_with_tool_results, on_message, session_id, issue, round + 1)
  end

  # ---- Usage accumulation ---------------------------------------------------

  defp accumulate_usage(state, nil), do: state

  defp accumulate_usage(state, usage) when is_map(usage) do
    current = state.cumulative_usage

    updated = %{
      input_tokens: current.input_tokens + (usage["input_tokens"] || 0),
      output_tokens: current.output_tokens + (usage["output_tokens"] || 0),
      total_tokens:
        current.total_tokens + (usage["input_tokens"] || 0) + (usage["output_tokens"] || 0),
      cache_creation_input_tokens:
        current.cache_creation_input_tokens + (usage["cache_creation_input_tokens"] || 0),
      cache_read_input_tokens:
        current.cache_read_input_tokens + (usage["cache_read_input_tokens"] || 0)
    }

    %{state | cumulative_usage: updated}
  end

  # ---- Event emission -------------------------------------------------------

  defp emit_event(state, on_message, event, extra) when is_function(on_message, 1) do
    usage = cumulative_usage_map(state.cumulative_usage)

    message =
      extra
      |> Map.put(:event, event)
      |> Map.put(:timestamp, DateTime.utc_now())
      |> Map.put(:usage, usage)

    on_message.(message)
  end

  # Converts atom-keyed internal usage to the string-keyed map the orchestrator
  # expects when computing token deltas.
  defp cumulative_usage_map(usage) do
    %{
      "input_tokens" => usage.input_tokens,
      "output_tokens" => usage.output_tokens,
      "total_tokens" => usage.input_tokens + usage.output_tokens
    }
  end

  # ---- Helpers --------------------------------------------------------------

  defp extract_text_result(response) do
    response["content"]
    |> Enum.filter(fn block -> block["type"] == "text" end)
    |> Enum.map_join("\n\n", fn block -> block["text"] end)
  end

  defp generate_conversation_id do
    "claude-" <> Base.encode16(:crypto.strong_rand_bytes(8), case: :lower)
  end

  defp issue_context(%{id: id, identifier: identifier}) do
    "issue_id=#{id} issue_identifier=#{identifier}"
  end

  defp issue_context(issue) when is_map(issue) do
    id = Map.get(issue, :id) || Map.get(issue, "id") || "unknown"
    identifier = Map.get(issue, :identifier) || Map.get(issue, "identifier") || "unknown"
    "issue_id=#{id} issue_identifier=#{identifier}"
  end

  defp issue_context(_), do: ""

  defp default_on_message(_message), do: :ok
end
