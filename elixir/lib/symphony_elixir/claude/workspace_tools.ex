defmodule SymphonyElixir.Claude.WorkspaceTools do
  @moduledoc """
  Sandboxed file and shell operations for the Claude direct-API agent.

  On macOS, wraps bash execution and file writes with `sandbox-exec` (seatbelt)
  to restrict write access to the workspace directory.  On other platforms, falls
  through to unsandboxed execution with a warning log.

  The sandbox profile template lives at `priv/sandbox/workspace.sb` and uses
  `__WORKSPACE__` as a placeholder that is substituted with the absolute
  workspace path at runtime.
  """

  require Logger
  alias SymphonyElixir.PathSafety

  @sandbox_profile_priv_path "priv/sandbox/workspace.sb"
  @workspace_placeholder "__WORKSPACE__"

  @doc """
  Executes a shell command in the given workspace directory.

  On macOS, the command is wrapped with `sandbox-exec` using a seatbelt profile
  that restricts write access to the workspace, `/tmp`, and `/dev/null`.
  On other platforms, a warning is logged and the command runs unsandboxed.

  Returns `{:ok, output, exit_code}` on success (including non-zero exit codes
  from the command itself), or `{:error, reason}` if sandboxed execution cannot
  be set up (e.g. the profile template is missing).
  """
  @spec bash_exec_local(String.t(), Path.t()) ::
          {:ok, String.t(), non_neg_integer()} | {:error, term()}
  def bash_exec_local(command, workspace) when is_binary(command) and is_binary(workspace) do
    case :os.type() do
      {:unix, :darwin} ->
        bash_exec_sandboxed(command, workspace)

      {os_type, _} ->
        Logger.warning(
          "sandbox-exec is only available on macOS; running bash_exec unsandboxed on #{os_type}"
        )

        bash_exec_unsandboxed(command, workspace)
    end
  end

  @doc """
  Writes content to a file, validating that it falls within the workspace.

  The path is first canonicalized and checked via `PathSafety.canonicalize/1`
  to ensure it lies inside the workspace (primary defense).  On macOS a
  `sandbox-exec` layer is then applied for OS-level defense-in-depth on top of
  the path validation.  On other platforms a warning is logged and the file is
  written directly.

  Parent directories are created as needed.  Returns `:ok` on success or
  `{:error, reason}` on failure.
  """
  @spec write_file_safe(Path.t(), iodata(), Path.t()) :: :ok | {:error, term()}
  def write_file_safe(path, content, workspace)
      when is_binary(path) and is_binary(workspace) do
    with {:ok, canonical_path} <- validate_path_in_workspace(path, workspace),
         {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace) do
      case :os.type() do
        {:unix, :darwin} ->
          write_file_sandboxed(canonical_path, content, canonical_workspace)

        {os_type, _} ->
          Logger.warning(
            "sandbox-exec is only available on macOS; writing file unsandboxed on #{os_type}"
          )

          write_file_unsandboxed(canonical_path, content)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Private implementation
  # ---------------------------------------------------------------------------

  defp bash_exec_sandboxed(command, workspace) do
    with {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace),
         {:ok, profile} <- build_sandbox_profile(canonical_workspace),
         {:ok, profile_path} <- write_temp_profile(profile) do
      try do
        {output, exit_code} =
          System.cmd(
            "sandbox-exec",
            ["-f", profile_path, "bash", "-c", command],
            cd: workspace,
            stderr_to_stdout: true
          )

        {:ok, output, exit_code}
      rescue
        error ->
          {:error, {:sandbox_exec_failed, Exception.message(error)}}
      after
        File.rm(profile_path)
      end
    end
  end

  defp bash_exec_unsandboxed(command, workspace) do
    {output, exit_code} =
      System.cmd("bash", ["-c", command], cd: workspace, stderr_to_stdout: true)

    {:ok, output, exit_code}
  end

  # Writes content to a staging file in /tmp (Elixir-native, pre-sandbox), then
  # uses sandbox-exec cp to copy it to the final destination.  The cp operation
  # is sandboxed and will be denied by the OS if the destination path somehow
  # falls outside the allowed write roots.
  defp write_file_sandboxed(canonical_path, content, canonical_workspace) do
    staging_path = "/tmp/.symphony-sandbox-stage-#{System.unique_integer([:positive])}"

    result = do_write_file_sandboxed(canonical_path, content, canonical_workspace, staging_path)
    File.rm(staging_path)
    result
  end

  defp do_write_file_sandboxed(path, content, canonical_workspace, staging_path) do
    with :ok <- File.write(staging_path, content),
         {:ok, profile} <- build_sandbox_profile(canonical_workspace),
         {:ok, profile_path} <- write_temp_profile(profile) do
      try do
        File.mkdir_p!(Path.dirname(path))

        script =
          "cp " <> shell_escape(staging_path) <> " " <> shell_escape(path)

        case System.cmd(
               "sandbox-exec",
               ["-f", profile_path, "bash", "-c", script],
               stderr_to_stdout: true
             ) do
          {_output, 0} ->
            :ok

          {output, code} ->
            {:error, {:write_sandboxed_failed, code, output}}
        end
      rescue
        error ->
          {:error, {:sandbox_exec_failed, Exception.message(error)}}
      after
        File.rm(profile_path)
      end
    end
  end

  defp write_file_unsandboxed(path, content) do
    File.mkdir_p!(Path.dirname(path))

    case File.write(path, content) do
      :ok -> :ok
      {:error, reason} -> {:error, {:file_write_failed, reason}}
    end
  end

  defp validate_path_in_workspace(path, workspace) do
    with {:ok, canonical_path} <- PathSafety.canonicalize(path),
         {:ok, canonical_workspace} <- PathSafety.canonicalize(workspace) do
      workspace_prefix = canonical_workspace <> "/"

      if String.starts_with?(canonical_path <> "/", workspace_prefix) do
        {:ok, canonical_path}
      else
        {:error, {:path_outside_workspace, canonical_path, canonical_workspace}}
      end
    end
  end

  defp build_sandbox_profile(canonical_workspace) do
    profile_template_path =
      Application.app_dir(:symphony_elixir, @sandbox_profile_priv_path)

    case File.read(profile_template_path) do
      {:ok, template} ->
        {:ok, String.replace(template, @workspace_placeholder, canonical_workspace)}

      {:error, reason} ->
        {:error, {:sandbox_profile_read_failed, reason}}
    end
  end

  defp write_temp_profile(profile) do
    path = "/tmp/.symphony-sandbox-profile-#{System.unique_integer([:positive])}.sb"

    case File.write(path, profile) do
      :ok -> {:ok, path}
      {:error, reason} -> {:error, {:sandbox_profile_write_failed, reason}}
    end
  end

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end
end
