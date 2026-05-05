defmodule SymphonyElixir.HandoffGate do
  @moduledoc """
  Validates that a running issue is actually ready to leave the active queue.
  """

  require Logger

  alias SymphonyElixir.{Config, Workspace}
  alias SymphonyElixir.Linear.Issue

  @type worker_host :: String.t() | nil

  @spec review_state?(String.t() | nil) :: boolean()
  def review_state?(state_name) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)

    Config.settings!().handoff.review_states
    |> Enum.any?(fn review_state -> normalize_issue_state(review_state) == normalized_state end)
  end

  def review_state?(_state_name), do: false

  @spec validate(Issue.t(), map()) :: :ok | {:error, [String.t()]}
  def validate(%Issue{} = issue, running_entry) when is_map(running_entry) do
    workspace_path = Map.get(running_entry, :workspace_path)
    worker_host = Map.get(running_entry, :worker_host)

    results =
      []
      |> maybe_add_result(validate_workspace(workspace_path, worker_host))
      |> maybe_add_result(validate_git_clean(workspace_path, worker_host))
      |> maybe_add_result(validate_git_pushed(workspace_path, worker_host))
      |> maybe_add_result(validate_custom_check(issue, workspace_path, worker_host))

    case Enum.reject(results, &is_nil/1) do
      [] ->
        :ok

      errors ->
        write_checkpoint(workspace_path, worker_host, errors)
        {:error, errors}
    end
  end

  def validate(_issue, _running_entry), do: {:error, ["missing running issue context"]}

  defp maybe_add_result(results, :ok), do: results
  defp maybe_add_result(results, {:error, reason}), do: [to_string(reason) | results]

  defp validate_workspace(workspace_path, nil) when is_binary(workspace_path) do
    cond do
      !File.dir?(workspace_path) -> {:error, "workspace does not exist: #{workspace_path}"}
      !File.dir?(Path.join(workspace_path, ".git")) -> {:error, "workspace is not a git checkout: #{workspace_path}"}
      true -> :ok
    end
  end

  defp validate_workspace(workspace_path, worker_host)
       when is_binary(workspace_path) and is_binary(worker_host),
       do: :ok

  defp validate_workspace(_workspace_path, _worker_host), do: {:error, "workspace path is not available yet"}

  defp validate_git_clean(workspace_path, nil) when is_binary(workspace_path) do
    case run_git(workspace_path, ["status", "--porcelain"]) do
      {:ok, ""} -> :ok
      {:ok, output} -> {:error, "git status is not clean:\n#{String.trim_trailing(output)}"}
      {:error, reason} -> {:error, "git status check failed: #{inspect(reason)}"}
    end
  end

  defp validate_git_clean(_workspace_path, worker_host) when is_binary(worker_host), do: :ok
  defp validate_git_clean(_workspace_path, _worker_host), do: :ok

  defp validate_git_pushed(workspace_path, nil) when is_binary(workspace_path) do
    with {:ok, upstream} <- run_git(workspace_path, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"]),
         {:ok, head} <- run_git(workspace_path, ["rev-parse", "HEAD"]),
         {:ok, upstream_head} <- run_git(workspace_path, ["rev-parse", String.trim(upstream)]),
         true <- String.trim(head) == String.trim(upstream_head) do
      :ok
    else
      false ->
        {:error, "local HEAD does not match its upstream branch"}

      {:error, {_output, _status}} ->
        {:error, "branch has no readable upstream; commit and push before handoff"}

      {:error, reason} ->
        {:error, "upstream check failed: #{inspect(reason)}"}
    end
  end

  defp validate_git_pushed(_workspace_path, worker_host) when is_binary(worker_host), do: :ok
  defp validate_git_pushed(_workspace_path, _worker_host), do: :ok

  defp validate_custom_check(issue, workspace_path, worker_host) when is_binary(workspace_path) do
    case Workspace.run_handoff_check_hook(workspace_path, issue, worker_host) do
      :ok ->
        :ok

      {:error, {:workspace_hook_failed, "handoff_check", status, output}} ->
        {:error, "handoff check failed with status #{status}:\n#{String.trim_trailing(to_string(output))}"}

      {:error, reason} ->
        {:error, "handoff check failed: #{inspect(reason)}"}
    end
  end

  defp validate_custom_check(_issue, _workspace_path, _worker_host), do: :ok

  defp run_git(workspace_path, args) do
    case System.cmd("git", ["-C", workspace_path | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      result -> {:error, result}
    end
  rescue
    error -> {:error, error}
  end

  defp write_checkpoint(workspace_path, nil, errors) when is_binary(workspace_path) do
    checkpoint_dir = Path.join([workspace_path, ".symphony", "checkpoints"])

    with true <- File.dir?(workspace_path),
         :ok <- File.mkdir_p(checkpoint_dir),
         {:ok, diff} <- run_git(workspace_path, ["diff", "--binary"]),
         {:ok, staged_diff} <- run_git(workspace_path, ["diff", "--cached", "--binary"]) do
      timestamp = DateTime.utc_now() |> DateTime.to_iso8601() |> String.replace(~r/[:.]/, "-")
      path = Path.join(checkpoint_dir, "#{timestamp}-handoff-gate.patch")
      body = checkpoint_body(errors, diff, staged_diff)

      if String.trim(body) != "" do
        File.write!(path, body)
        Logger.info("Wrote handoff checkpoint patch path=#{path}")
      end
    else
      _ -> :ok
    end
  rescue
    error ->
      Logger.warning("Failed to write handoff checkpoint: #{Exception.message(error)}")
  end

  defp write_checkpoint(_workspace_path, _worker_host, _errors), do: :ok

  defp checkpoint_body(errors, diff, staged_diff) do
    [
      "# Symphony handoff gate checkpoint",
      "",
      "Gate failures:",
      Enum.map_join(errors, "\n", &("- " <> String.replace(&1, "\n", "\n  "))),
      "",
      "## Staged diff",
      "",
      staged_diff,
      "",
      "## Working tree diff",
      "",
      diff
    ]
    |> Enum.join("\n")
  end

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end
end
