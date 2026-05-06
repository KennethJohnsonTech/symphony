defmodule SymphonyElixir.HandoffGate do
  @moduledoc """
  Validates that a running issue is actually ready to leave the active queue.
  """

  require Logger

  alias SymphonyElixir.{Config, SSH, Workspace}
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
    git_pushed_result = validate_git_pushed(workspace_path, worker_host)
    post_merge_missing_upstream? = post_merge_missing_upstream?(issue, git_pushed_result, workspace_path, worker_host)
    git_pushed_gate_result = if post_merge_missing_upstream?, do: :ok, else: git_pushed_result

    custom_check_result =
      if post_merge_missing_upstream? do
        :ok
      else
        validate_custom_check(issue, workspace_path, worker_host)
      end

    results =
      []
      |> maybe_add_result(validate_workspace(workspace_path, worker_host))
      |> maybe_add_result(validate_git_clean(workspace_path, worker_host))
      |> maybe_add_result(git_pushed_gate_result)
      |> maybe_add_result(custom_check_result)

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
      !File.dir?(workspace_path) ->
        {:error, "workspace does not exist: #{workspace_path}"}

      true ->
        case run_git(workspace_path, ["rev-parse", "--is-inside-work-tree"], nil) do
          {:ok, "true\n"} -> :ok
          {:ok, output} -> {:error, "workspace is not a git checkout: #{workspace_path} (#{String.trim(output)})"}
          {:error, reason} -> {:error, "workspace is not a git checkout: #{workspace_path} (#{inspect(reason)})"}
        end
    end
  end

  defp validate_workspace(workspace_path, worker_host)
       when is_binary(workspace_path) and is_binary(worker_host) do
    case run_git(workspace_path, ["rev-parse", "--is-inside-work-tree"], worker_host) do
      {:ok, "true\n"} -> :ok
      {:ok, output} -> {:error, "remote workspace is not a git checkout: #{workspace_path} (#{String.trim(output)})"}
      {:error, reason} -> {:error, "remote workspace is not a git checkout: #{workspace_path} (#{inspect(reason)})"}
    end
  end

  defp validate_workspace(_workspace_path, _worker_host), do: {:error, "workspace path is not available yet"}

  defp validate_git_clean(workspace_path, nil) when is_binary(workspace_path) do
    case run_git(workspace_path, ["status", "--porcelain"], nil) do
      {:ok, ""} -> :ok
      {:ok, output} -> {:error, "git status is not clean:\n#{String.trim_trailing(output)}"}
      {:error, reason} -> {:error, "git status check failed: #{inspect(reason)}"}
    end
  end

  defp validate_git_clean(workspace_path, worker_host) when is_binary(workspace_path) and is_binary(worker_host) do
    case run_git(workspace_path, ["status", "--porcelain"], worker_host) do
      {:ok, ""} -> :ok
      {:ok, output} -> {:error, "remote git status is not clean:\n#{String.trim_trailing(output)}"}
      {:error, reason} -> {:error, "remote git status check failed: #{inspect(reason)}"}
    end
  end

  defp validate_git_clean(_workspace_path, _worker_host), do: :ok

  defp post_merge_missing_upstream?(issue, git_pushed_result, workspace_path, worker_host) do
    missing_upstream?(git_pushed_result) and linked_pr_merged?(issue, workspace_path, worker_host)
  end

  defp missing_upstream?({:error, reason}) do
    reason
    |> to_string()
    |> String.contains?("branch has no readable upstream")
  end

  defp missing_upstream?(_result), do: false

  defp validate_git_pushed(workspace_path, nil) when is_binary(workspace_path) do
    validate_git_pushed_for_worker(workspace_path, nil, "")
  end

  defp validate_git_pushed(workspace_path, worker_host) when is_binary(workspace_path) and is_binary(worker_host) do
    validate_git_pushed_for_worker(workspace_path, worker_host, "remote ")
  end

  defp validate_git_pushed(_workspace_path, _worker_host), do: :ok

  defp validate_git_pushed_for_worker(workspace_path, worker_host, prefix) do
    with {:ok, upstream} <- run_git(workspace_path, ["rev-parse", "--abbrev-ref", "--symbolic-full-name", "@{u}"], worker_host),
         {:ok, head} <- run_git(workspace_path, ["rev-parse", "HEAD"], worker_host),
         {:ok, upstream_head} <- run_git(workspace_path, ["rev-parse", String.trim(upstream)], worker_host),
         true <- String.trim(head) == String.trim(upstream_head) do
      :ok
    else
      false ->
        {:error, "#{prefix}local HEAD does not match its upstream branch"}

      {:error, {_output, _status}} ->
        {:error, "#{prefix}branch has no readable upstream; commit and push before handoff"}

      {:error, reason} ->
        {:error, "#{prefix}upstream check failed: #{inspect(reason)}"}
    end
  end

  defp linked_pr_merged?(%Issue{} = issue, workspace_path, worker_host) when is_binary(workspace_path) do
    issue
    |> linked_pr_refs(workspace_path, worker_host)
    |> Enum.any?(fn pr_ref ->
      case run_gh_pr_state(workspace_path, pr_ref, worker_host) do
        {:ok, state} -> String.trim(state) == "MERGED"
        {:error, _reason} -> false
      end
    end)
  end

  defp linked_pr_merged?(_issue, _workspace_path, _worker_host), do: false

  defp linked_pr_refs(%Issue{} = issue, workspace_path, worker_host) do
    issue_refs =
      [issue.description, issue.title, issue.branch_name, issue.url]
      |> Enum.flat_map(&extract_pr_refs/1)
      |> Enum.uniq()

    case issue_refs do
      [] -> current_branch_refs(workspace_path, worker_host)
      refs -> refs
    end
  end

  defp extract_pr_refs(text) when is_binary(text) do
    github_pr_urls =
      ~r{https://github\.com/[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+/pull/\d+}
      |> Regex.scan(text)
      |> List.flatten()

    pr_numbers =
      ~r/\bPR\s*#(\d+)\b/i
      |> Regex.scan(text, capture: :all_but_first)
      |> List.flatten()

    github_pr_urls ++ pr_numbers
  end

  defp extract_pr_refs(_text), do: []

  defp current_branch_refs(workspace_path, worker_host) do
    case run_git(workspace_path, ["branch", "--show-current"], worker_host) do
      {:ok, branch} ->
        branch
        |> String.trim()
        |> case do
          "" -> []
          branch_name -> [branch_name]
        end

      {:error, _reason} ->
        []
    end
  end

  defp run_gh_pr_state(workspace_path, pr_ref, nil) do
    case System.cmd("gh", ["pr", "view", pr_ref, "--json", "state", "--jq", ".state"], cd: workspace_path, stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      result -> {:error, result}
    end
  rescue
    error -> {:error, error}
  end

  defp run_gh_pr_state(workspace_path, pr_ref, worker_host) when is_binary(worker_host) do
    command =
      "cd #{shell_escape(workspace_path)} && gh pr view #{shell_escape(pr_ref)} --json state --jq .state"

    case SSH.run(worker_host, command, stderr_to_stdout: true) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, result} -> {:error, result}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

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

  defp run_git(workspace_path, args, nil) do
    case System.cmd("git", ["-C", workspace_path | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, output}
      result -> {:error, result}
    end
  rescue
    error -> {:error, error}
  end

  defp run_git(workspace_path, args, worker_host) when is_binary(worker_host) do
    command =
      "cd #{shell_escape(workspace_path)} && git " <>
        Enum.map_join(args, " ", &shell_escape/1)

    case SSH.run(worker_host, command, stderr_to_stdout: true) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, result} -> {:error, result}
      {:error, reason} -> {:error, reason}
    end
  rescue
    error -> {:error, error}
  end

  defp write_checkpoint(workspace_path, nil, errors) when is_binary(workspace_path) do
    checkpoint_dir = Path.join([workspace_path, ".symphony", "checkpoints"])

    with true <- File.dir?(workspace_path),
         :ok <- File.mkdir_p(checkpoint_dir),
         {:ok, diff} <- run_git(workspace_path, ["diff", "--binary"], nil),
         {:ok, staged_diff} <- run_git(workspace_path, ["diff", "--cached", "--binary"], nil) do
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

  defp write_checkpoint(workspace_path, worker_host, errors)
       when is_binary(workspace_path) and is_binary(worker_host) do
    checkpoint_dir = Path.join([workspace_path, ".symphony", "checkpoints"])
    timestamp = DateTime.utc_now() |> DateTime.to_iso8601() |> String.replace(~r/[:.]/, "-")
    path = Path.join(checkpoint_dir, "#{timestamp}-handoff-gate.patch")

    with {:ok, diff} <- run_git(workspace_path, ["diff", "--binary"], worker_host),
         {:ok, staged_diff} <- run_git(workspace_path, ["diff", "--cached", "--binary"], worker_host) do
      body = checkpoint_body(errors, diff, staged_diff)

      if String.trim(body) != "" do
        encoded = Base.encode64(body)

        command =
          "mkdir -p #{shell_escape(checkpoint_dir)} && printf %s #{shell_escape(encoded)} | base64 --decode > #{shell_escape(path)}"

        case SSH.run(worker_host, command, stderr_to_stdout: true) do
          {:ok, {_output, 0}} ->
            Logger.info("Wrote remote handoff checkpoint patch worker_host=#{worker_host} path=#{path}")

          {:ok, {output, status}} ->
            Logger.warning("Failed to write remote handoff checkpoint status=#{status}: #{String.trim_trailing(output)}")

          {:error, reason} ->
            Logger.warning("Failed to write remote handoff checkpoint: #{inspect(reason)}")
        end
      end
    else
      _ -> :ok
    end
  rescue
    error ->
      Logger.warning("Failed to write remote handoff checkpoint: #{Exception.message(error)}")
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

  defp shell_escape(value) when is_binary(value) do
    "'" <> String.replace(value, "'", "'\"'\"'") <> "'"
  end
end
