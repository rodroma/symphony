defmodule SymphonyElixir.Claude.ToolHandler do
  @moduledoc """
  Dispatches tool calls from Claude API responses and provides tool definitions.
  """

  require Logger
  alias SymphonyElixir.Claude.WorkspaceTools
  alias SymphonyElixir.Linear.Client

  @doc """
  Return tool definitions in Claude API format for the Messages API request.
  """
  @spec tool_definitions() :: [map()]
  def tool_definitions do
    [
      bash_exec_definition(),
      read_file_definition(),
      write_file_definition(),
      list_files_definition(),
      linear_graphql_definition()
    ]
  end

  @doc """
  Execute a tool call and return the result as a content/is_error map.
  """
  @spec execute(String.t(), map(), keyword()) :: %{content: String.t(), is_error: boolean()}
  def execute(tool_name, input, opts \\ [])

  def execute("bash_exec", input, opts), do: dispatch(WorkspaceTools, :bash_exec, input, opts)
  def execute("read_file", input, opts), do: dispatch(WorkspaceTools, :read_file, input, opts)
  def execute("write_file", input, opts), do: dispatch(WorkspaceTools, :write_file, input, opts)
  def execute("list_files", input, opts), do: dispatch(WorkspaceTools, :list_files, input, opts)
  def execute("linear_graphql", input, opts), do: execute_linear_graphql(input, opts)

  def execute(unknown, _input, _opts) do
    Logger.warning("ToolHandler received unknown tool: #{inspect(unknown)}")

    %{
      content:
        "Unknown tool: #{unknown}. Available: bash_exec, read_file, write_file, list_files, linear_graphql",
      is_error: true
    }
  end

  # ---- tool definitions ----

  defp bash_exec_definition do
    %{
      "name" => "bash_exec",
      "description" =>
        "Execute a bash command in the workspace directory. Use for running tests, git operations, build commands, installing dependencies, etc. The command runs with the workspace as the current directory.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "command" => %{
            "type" => "string",
            "description" => "The bash command to execute"
          }
        },
        "required" => ["command"]
      }
    }
  end

  defp read_file_definition do
    %{
      "name" => "read_file",
      "description" =>
        "Read the contents of a file from the workspace. Supports optional offset and limit for reading portions of large files.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Relative path to the file within the workspace"
          },
          "offset" => %{
            "type" => "integer",
            "description" => "0-based line number to start reading from (optional)"
          },
          "limit" => %{
            "type" => "integer",
            "description" => "Maximum number of lines to return (optional)"
          }
        },
        "required" => ["path"]
      }
    }
  end

  defp write_file_definition do
    %{
      "name" => "write_file",
      "description" =>
        "Write content to a file in the workspace. Creates parent directories if needed. Use for creating or overwriting files.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "path" => %{
            "type" => "string",
            "description" => "Relative path to the file within the workspace"
          },
          "content" => %{
            "type" => "string",
            "description" => "The content to write to the file"
          }
        },
        "required" => ["path", "content"]
      }
    }
  end

  defp list_files_definition do
    %{
      "name" => "list_files",
      "description" =>
        "List files in the workspace matching a glob pattern. Returns relative paths.",
      "input_schema" => %{
        "type" => "object",
        "properties" => %{
          "pattern" => %{
            "type" => "string",
            "description" =>
              "Glob pattern to match files against, e.g. \"**/*.ex\" or \"lib/**/*.ex\""
          }
        },
        "required" => ["pattern"]
      }
    }
  end

  defp linear_graphql_definition do
    %{
      "name" => "linear_graphql",
      "description" =>
        "Execute a GraphQL query or mutation against the Linear API using Symphony's configured authentication. Use for reading/updating issues, posting comments, managing attachments.",
      "input_schema" => %{
        "type" => "object",
        "additionalProperties" => false,
        "properties" => %{
          "query" => %{
            "type" => "string",
            "description" => "GraphQL query or mutation document to execute against Linear."
          },
          "variables" => %{
            "type" => "object",
            "description" => "Optional GraphQL variables object.",
            "additionalProperties" => true
          }
        },
        "required" => ["query"]
      }
    }
  end

  # ---- dispatch ----

  defp dispatch(module, fun, input, opts) do
    workspace = Keyword.get(opts, :workspace)
    worker_host = Keyword.get(opts, :worker_host)
    sandbox_opts = [workspace: workspace, worker_host: worker_host]

    Logger.info("ToolHandler dispatching #{module}.#{fun} workspace=#{inspect(workspace)}")

    try do
      case apply(module, fun, [input, sandbox_opts]) do
        {:ok, content} ->
          %{content: content, is_error: false}

        {:error, reason} when is_binary(reason) ->
          Logger.warning("ToolHandler #{module}.#{fun} returned error: #{reason}")
          %{content: reason, is_error: true}

        {:error, reason} ->
          message = inspect(reason)
          Logger.warning("ToolHandler #{module}.#{fun} returned error: #{message}")
          %{content: message, is_error: true}
      end
    rescue
      e ->
        message = Exception.message(e)
        Logger.error("ToolHandler #{module}.#{fun} raised: #{message}")
        %{content: "Tool execution raised an exception: #{message}", is_error: true}
    end
  end

  # ---- linear_graphql ----

  defp execute_linear_graphql(input, opts) do
    linear_client = Keyword.get(opts, :linear_client, &Client.graphql/3)

    Logger.info("ToolHandler linear_graphql executing")

    result =
      with {:ok, query, variables} <- normalize_linear_graphql_arguments(input),
           {:ok, response} <- linear_client.(query, variables, []) do
        graphql_response(response)
      else
        {:error, reason} ->
          linear_failure_response(reason)
      end

    result
  end

  defp normalize_linear_graphql_arguments(arguments) when is_binary(arguments) do
    case String.trim(arguments) do
      "" -> {:error, :missing_query}
      query -> {:ok, query, %{}}
    end
  end

  defp normalize_linear_graphql_arguments(arguments) when is_map(arguments) do
    with {:ok, query} <- normalize_query(arguments),
         {:ok, variables} <- normalize_variables(arguments) do
      {:ok, query, variables}
    end
  end

  defp normalize_linear_graphql_arguments(_arguments), do: {:error, :invalid_arguments}

  defp normalize_query(arguments) do
    case Map.get(arguments, "query") || Map.get(arguments, :query) do
      query when is_binary(query) ->
        case String.trim(query) do
          "" -> {:error, :missing_query}
          trimmed -> {:ok, trimmed}
        end

      _ ->
        {:error, :missing_query}
    end
  end

  defp normalize_variables(arguments) do
    case Map.get(arguments, "variables") || Map.get(arguments, :variables) || %{} do
      variables when is_map(variables) -> {:ok, variables}
      _ -> {:error, :invalid_variables}
    end
  end

  defp graphql_response(response) do
    is_error =
      case response do
        %{"errors" => errors} when is_list(errors) and errors != [] -> true
        %{errors: errors} when is_list(errors) and errors != [] -> true
        _ -> false
      end

    content = Jason.encode!(response, pretty: true)
    %{content: content, is_error: is_error}
  end

  defp linear_failure_response(reason) do
    message = linear_error_message(reason)
    Logger.warning("ToolHandler linear_graphql error: #{message}")
    payload = Jason.encode!(%{"error" => %{"message" => message}}, pretty: true)
    %{content: payload, is_error: true}
  end

  defp linear_error_message(:missing_query) do
    "`linear_graphql` requires a non-empty `query` string."
  end

  defp linear_error_message(:invalid_arguments) do
    "`linear_graphql` expects either a GraphQL query string or an object with `query` and optional `variables`."
  end

  defp linear_error_message(:invalid_variables) do
    "`linear_graphql.variables` must be a JSON object when provided."
  end

  defp linear_error_message(:missing_linear_api_token) do
    "Symphony is missing Linear auth. Set `linear.api_key` in `WORKFLOW.md` or export `LINEAR_API_KEY`."
  end

  defp linear_error_message({:linear_api_status, status}) do
    "Linear GraphQL request failed with HTTP #{status}."
  end

  defp linear_error_message({:linear_api_request, reason}) do
    "Linear GraphQL request failed before receiving a successful response: #{inspect(reason)}"
  end

  defp linear_error_message(reason) do
    "Linear GraphQL tool execution failed: #{inspect(reason)}"
  end
end
