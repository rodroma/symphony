defmodule SymphonyElixir.Claude.WorkspaceTools do
  @moduledoc """
  Sandboxed tool implementations for workspace operations.
  All file paths are validated to stay within the workspace root.
  """

  require Logger
  alias SymphonyElixir.{PathSafety, SSH}

  @max_output_bytes 100_000

  @type sandbox_opts :: [workspace: Path.t(), worker_host: String.t() | nil]

  @doc "Execute a bash command in the workspace directory."
  @spec bash_exec(map(), sandbox_opts()) :: {:ok, String.t()} | {:error, String.t()}
  def bash_exec(%{"command" => command}, opts) when is_binary(command) do
    workspace = Keyword.fetch!(opts, :workspace)
    worker_host = Keyword.get(opts, :worker_host)

    Logger.info("WorkspaceTools bash_exec worker_host=#{inspect(worker_host)} command=#{inspect(command)}")

    case worker_host do
      nil ->
        bash_exec_local(command, workspace)

      host ->
        bash_exec_remote(command, workspace, host)
    end
  end

  @doc "Read the contents of a file from the workspace."
  @spec read_file(map(), sandbox_opts()) :: {:ok, String.t()} | {:error, String.t()}
  def read_file(%{"path" => path} = input, opts) when is_binary(path) do
    workspace = Keyword.fetch!(opts, :workspace)
    worker_host = Keyword.get(opts, :worker_host)
    offset = parse_non_neg_integer(Map.get(input, "offset"))
    limit = parse_non_neg_integer(Map.get(input, "limit"))

    Logger.info("WorkspaceTools read_file path=#{inspect(path)} offset=#{inspect(offset)} limit=#{inspect(limit)}")

    case validate_path(path, workspace, worker_host) do
      {:ok, safe_path} ->
        read_file_safe(safe_path, offset, limit, workspace, worker_host)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "Write content to a file in the workspace."
  @spec write_file(map(), sandbox_opts()) :: {:ok, String.t()} | {:error, String.t()}
  def write_file(%{"path" => path, "content" => content}, opts)
      when is_binary(path) and is_binary(content) do
    workspace = Keyword.fetch!(opts, :workspace)
    worker_host = Keyword.get(opts, :worker_host)

    Logger.info("WorkspaceTools write_file path=#{inspect(path)} byte_size=#{byte_size(content)}")

    case validate_path(path, workspace, worker_host) do
      {:ok, safe_path} ->
        write_file_safe(safe_path, content, worker_host)

      {:error, reason} ->
        {:error, reason}
    end
  end

  @doc "List files in the workspace matching a glob pattern."
  @spec list_files(map(), sandbox_opts()) :: {:ok, String.t()} | {:error, String.t()}
  def list_files(%{"pattern" => pattern}, opts) when is_binary(pattern) do
    workspace = Keyword.fetch!(opts, :workspace)
    worker_host = Keyword.get(opts, :worker_host)

    Logger.info("WorkspaceTools list_files pattern=#{inspect(pattern)} workspace=#{inspect(workspace)}")

    case worker_host do
      nil ->
        list_files_local(pattern, workspace)

      host ->
        list_files_remote(pattern, workspace, host)
    end
  end

  # ---- bash_exec ----

  defp bash_exec_local(command, workspace) do
    {output, exit_code} =
      System.cmd("bash", ["-c", command],
        cd: workspace,
        stderr_to_stdout: true
      )

    truncated = truncate_bytes(output)

    if exit_code == 0 do
      {:ok, truncated}
    else
      {:ok, "Exit code: #{exit_code}\n#{truncated}"}
    end
  rescue
    e ->
      {:error, "bash_exec failed: #{Exception.message(e)}"}
  end

  defp bash_exec_remote(command, workspace, host) do
    remote_command = "cd #{shell_escape(workspace)} && #{command}"

    case SSH.run(host, remote_command, stderr_to_stdout: true) do
      {:ok, {output, exit_code}} ->
        truncated = truncate_bytes(output)

        if exit_code == 0 do
          {:ok, truncated}
        else
          {:ok, "Exit code: #{exit_code}\n#{truncated}"}
        end

      {:error, reason} ->
        Logger.error("WorkspaceTools bash_exec SSH error: #{inspect(reason)}")
        {:error, "SSH execution failed: #{inspect(reason)}"}
    end
  end

  # ---- read_file ----

  defp read_file_safe(safe_path, offset, limit, _workspace, nil) do
    case File.read(safe_path) do
      {:ok, contents} ->
        sliced = slice_lines(contents, offset, limit)
        {:ok, truncate_bytes(sliced)}

      {:error, reason} ->
        {:error, "Failed to read file #{safe_path}: #{:file.format_error(reason)}"}
    end
  end

  defp read_file_safe(safe_path, offset, limit, _workspace, host) do
    case SSH.run(host, "cat #{shell_escape(safe_path)}") do
      {:ok, {contents, 0}} ->
        sliced = slice_lines(contents, offset, limit)
        {:ok, truncate_bytes(sliced)}

      {:ok, {output, exit_code}} ->
        {:error, "Remote read failed (exit #{exit_code}): #{output}"}

      {:error, reason} ->
        Logger.error("WorkspaceTools read_file SSH error: #{inspect(reason)}")
        {:error, "SSH read failed: #{inspect(reason)}"}
    end
  end

  defp slice_lines(contents, nil, nil), do: contents

  defp slice_lines(contents, offset, limit) do
    lines = String.split(contents, "\n", trim: false)

    effective_offset = offset || 0
    sliced = if is_nil(limit), do: Enum.drop(lines, effective_offset), else: Enum.slice(lines, effective_offset, limit)

    Enum.join(sliced, "\n")
  end

  # ---- write_file ----

  defp write_file_safe(safe_path, content, nil) do
    parent_dir = Path.dirname(safe_path)
    byte_count = byte_size(content)

    with :ok <- File.mkdir_p(parent_dir),
         :ok <- File.write(safe_path, content) do
      {:ok, "File written: #{safe_path} (#{byte_count} bytes)"}
    else
      {:error, reason} ->
        {:error, "Failed to write file #{safe_path}: #{:file.format_error(reason)}"}
    end
  end

  defp write_file_safe(safe_path, content, host) do
    byte_count = byte_size(content)
    parent_dir = Path.dirname(safe_path)

    # Use a heredoc via printf to handle arbitrary content safely
    encoded = Base.encode64(content)

    remote_command =
      "mkdir -p #{shell_escape(parent_dir)} && printf '%s' #{shell_escape(encoded)} | base64 -d > #{shell_escape(safe_path)}"

    case SSH.run(host, remote_command) do
      {:ok, {_output, 0}} ->
        {:ok, "File written: #{safe_path} (#{byte_count} bytes)"}

      {:ok, {output, exit_code}} ->
        {:error, "Remote write failed (exit #{exit_code}): #{output}"}

      {:error, reason} ->
        Logger.error("WorkspaceTools write_file SSH error: #{inspect(reason)}")
        {:error, "SSH write failed: #{inspect(reason)}"}
    end
  end

  # ---- list_files ----

  defp list_files_local(pattern, workspace) do
    full_pattern = Path.join(workspace, pattern)
    matches = Path.wildcard(full_pattern)

    workspace_prefix = String.trim_trailing(workspace, "/") <> "/"

    relative_paths =
      matches
      |> Enum.map(fn path ->
        if String.starts_with?(path, workspace_prefix) do
          String.slice(path, byte_size(workspace_prefix), byte_size(path))
        else
          path
        end
      end)
      |> Enum.sort()

    {:ok, Enum.join(relative_paths, "\n")}
  end

  defp list_files_remote(pattern, workspace, host) do
    # Use find for reliable glob matching on remote; limit to 500 results
    remote_command =
      "cd #{shell_escape(workspace)} && find . -name #{shell_escape(pattern)} -type f | head -500"

    case SSH.run(host, remote_command) do
      {:ok, {output, _exit_code}} ->
        # Strip leading "./" from find output for cleaner paths
        paths =
          output
          |> String.split("\n", trim: true)
          |> Enum.map(fn path ->
            case path do
              "./" <> rest -> rest
              other -> other
            end
          end)
          |> Enum.sort()

        {:ok, Enum.join(paths, "\n")}

      {:error, reason} ->
        Logger.error("WorkspaceTools list_files SSH error: #{inspect(reason)}")
        {:error, "SSH list failed: #{inspect(reason)}"}
    end
  end

  # ---- path validation ----

  defp validate_path(user_path, workspace, nil) do
    # For local execution, fully resolve symlinks and enforce containment
    joined = Path.join(workspace, user_path)
    expanded = Path.expand(joined)

    with {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace),
         {:ok, canonical_path} <- PathSafety.canonicalize(expanded) do
      workspace_prefix = canonical_workspace <> "/"

      cond do
        canonical_path == canonical_workspace ->
          {:error, "Path resolves to the workspace root itself, which is not allowed"}

        String.starts_with?(canonical_path <> "/", workspace_prefix) ->
          {:ok, canonical_path}

        String.starts_with?(expanded <> "/", workspace_prefix) ->
          {:error, "Path escapes workspace via symlink: #{user_path}"}

        true ->
          {:error, "Path escapes workspace: #{user_path}"}
      end
    else
      {:error, {:path_canonicalize_failed, path, reason}} ->
        {:error, "Path canonicalization failed for #{path}: #{inspect(reason)}"}
    end
  end

  defp validate_path(user_path, workspace, _worker_host) do
    # For remote execution, do a syntactic check — we cannot resolve symlinks locally
    joined = Path.join(workspace, user_path)
    expanded = Path.expand(joined)
    workspace_prefix = String.trim_trailing(workspace, "/") <> "/"

    if String.starts_with?(expanded <> "/", workspace_prefix) do
      {:ok, expanded}
    else
      {:error, "Path escapes workspace: #{user_path}"}
    end
  end

  # ---- helpers ----

  defp truncate_bytes(content) when is_binary(content) do
    if byte_size(content) > @max_output_bytes do
      binary_part(content, 0, @max_output_bytes) <>
        "\n...[output truncated at #{@max_output_bytes} bytes]"
    else
      content
    end
  end

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end

  defp parse_non_neg_integer(value) when is_integer(value) and value >= 0, do: value
  defp parse_non_neg_integer(value) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 0 -> n
      _ -> nil
    end
  end

  defp parse_non_neg_integer(_), do: nil
end
