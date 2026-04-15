defmodule SymphonyElixir.Claude.WorkspaceToolsTest do
  use ExUnit.Case

  import ExUnit.CaptureLog

  alias SymphonyElixir.Claude.WorkspaceTools
  alias SymphonyElixir.PathSafety

  setup do
    workspace =
      Path.join(
        System.tmp_dir!(),
        "symphony-workspace-tools-test-#{System.unique_integer([:positive])}"
      )

    File.mkdir_p!(workspace)
    {:ok, canonical_workspace} = PathSafety.canonicalize(workspace)
    on_exit(fn -> File.rm_rf(workspace) end)

    {:ok, workspace: workspace, canonical_workspace: canonical_workspace}
  end

  # ---------------------------------------------------------------------------
  # bash_exec_local/2 — macOS sandboxed path
  # ---------------------------------------------------------------------------

  describe "bash_exec_local/2 on macOS" do
    test "returns {:ok, output, 0} for a successful command", %{workspace: workspace} do
      assert {:ok, output, 0} = WorkspaceTools.bash_exec_local("echo hello", workspace)
      assert String.trim(output) == "hello"
    end

    test "returns {:ok, output, exit_code} for a failing command", %{workspace: workspace} do
      assert {:ok, _output, 42} = WorkspaceTools.bash_exec_local("exit 42", workspace)
    end

    test "captures stderr merged into output", %{workspace: workspace} do
      assert {:ok, output, 1} =
               WorkspaceTools.bash_exec_local("echo err >&2; exit 1", workspace)

      assert String.trim(output) == "err"
    end

    test "command runs with workspace as cwd", %{
      workspace: workspace,
      canonical_workspace: canonical_workspace
    } do
      assert {:ok, output, 0} = WorkspaceTools.bash_exec_local("pwd", workspace)
      # pwd returns the canonical (symlink-resolved) path on macOS
      assert String.trim(output) == canonical_workspace
    end

    test "writes to workspace directory succeed", %{workspace: workspace} do
      target = Path.join(workspace, "sandbox-created.txt")

      assert {:ok, _output, 0} =
               WorkspaceTools.bash_exec_local("touch #{shell_escape(target)}", workspace)

      assert File.exists?(target)
    end

    test "writes to /tmp succeed (explicitly allowed)", %{workspace: workspace} do
      tmp_file = "/tmp/symphony-sandbox-test-#{System.unique_integer([:positive])}"

      on_exit(fn -> File.rm(tmp_file) end)

      assert {:ok, _output, 0} =
               WorkspaceTools.bash_exec_local("touch #{shell_escape(tmp_file)}", workspace)

      assert File.exists?(tmp_file)
    end

    test "writes outside workspace are denied by the OS sandbox", %{workspace: workspace} do
      home = System.get_env("HOME") || "/Users/#{System.get_env("USER")}"
      evil_file = Path.join(home, "symphony-evil-test-#{System.unique_integer([:positive])}")

      assert {:ok, output, exit_code} =
               WorkspaceTools.bash_exec_local("touch #{shell_escape(evil_file)} 2>&1", workspace)

      refute File.exists?(evil_file)
      assert exit_code != 0 or output =~ "Operation not permitted"
    end

    test "reads from outside workspace are allowed", %{workspace: workspace} do
      assert {:ok, output, 0} =
               WorkspaceTools.bash_exec_local("cat /etc/hosts | head -1", workspace)

      assert output != ""
    end

    test "standard CLI tools remain accessible", %{workspace: workspace} do
      assert {:ok, output, 0} = WorkspaceTools.bash_exec_local("git --version", workspace)
      assert output =~ "git version"
    end

    test "creates nested directories within workspace", %{
      workspace: workspace,
      canonical_workspace: canonical_workspace
    } do
      nested = Path.join(canonical_workspace, "a/b/c")

      assert {:ok, _output, 0} =
               WorkspaceTools.bash_exec_local("mkdir -p #{shell_escape(nested)}", workspace)

      assert File.dir?(nested)
    end
  end

  # ---------------------------------------------------------------------------
  # write_file_safe/3 — macOS sandboxed path
  # ---------------------------------------------------------------------------

  describe "write_file_safe/3 on macOS" do
    test "writes a file within the workspace", %{workspace: workspace} do
      path = Path.join(workspace, "hello.txt")
      assert :ok = WorkspaceTools.write_file_safe(path, "Hello, World!", workspace)
      assert File.read!(path) == "Hello, World!"
    end

    test "creates parent directories as needed", %{workspace: workspace} do
      path = Path.join(workspace, "subdir/nested/file.txt")
      assert :ok = WorkspaceTools.write_file_safe(path, "nested content", workspace)
      assert File.read!(path) == "nested content"
    end

    test "overwrites an existing file", %{workspace: workspace} do
      path = Path.join(workspace, "overwrite.txt")
      File.write!(path, "original")
      assert :ok = WorkspaceTools.write_file_safe(path, "updated", workspace)
      assert File.read!(path) == "updated"
    end

    test "writes binary content correctly", %{workspace: workspace} do
      path = Path.join(workspace, "binary.bin")
      binary = <<0, 1, 2, 3, 255, 254, 253>>
      assert :ok = WorkspaceTools.write_file_safe(path, binary, workspace)
      assert File.read!(path) == binary
    end

    test "rejects a path outside the workspace", %{workspace: workspace} do
      outside_path = Path.join(Path.dirname(workspace), "outside.txt")

      assert {:error, {:path_outside_workspace, _canonical_path, _canonical_workspace}} =
               WorkspaceTools.write_file_safe(outside_path, "evil", workspace)

      refute File.exists?(outside_path)
    end

    test "rejects an absolute path escaping workspace via parent traversal",
         %{workspace: workspace} do
      traversal_path = Path.join(workspace, "../../etc/evil")

      assert {:error, {:path_outside_workspace, _canonical_path, _canonical_workspace}} =
               WorkspaceTools.write_file_safe(traversal_path, "evil", workspace)
    end

    test "rejects a path to the workspace root's parent", %{workspace: workspace} do
      parent = Path.dirname(workspace)

      assert {:error, {:path_outside_workspace, _canonical_path, _canonical_workspace}} =
               WorkspaceTools.write_file_safe(parent, "evil", workspace)
    end
  end

  # ---------------------------------------------------------------------------
  # Non-Darwin fallthrough — verify warning is absent on macOS
  # ---------------------------------------------------------------------------

  describe "non-Darwin fallthrough warning" do
    test "bash_exec_local does not log a sandbox warning on macOS",
         %{workspace: workspace} do
      log =
        capture_log(fn ->
          WorkspaceTools.bash_exec_local("echo hi", workspace)
        end)

      case :os.type() do
        {:unix, :darwin} ->
          refute log =~ "unsandboxed"

        _ ->
          assert log =~ "unsandboxed"
      end
    end

    test "write_file_safe does not log a sandbox warning on macOS",
         %{workspace: workspace} do
      path = Path.join(workspace, "warn-test.txt")

      log =
        capture_log(fn ->
          WorkspaceTools.write_file_safe(path, "content", workspace)
        end)

      case :os.type() do
        {:unix, :darwin} ->
          refute log =~ "unsandboxed"

        _ ->
          assert log =~ "unsandboxed"
      end
    end
  end

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end
end
