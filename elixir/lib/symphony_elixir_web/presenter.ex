defmodule SymphonyElixirWeb.Presenter do
  @moduledoc """
  Shared projections for the observability API and dashboard.
  """

  alias SymphonyElixir.{Config, Orchestrator, StatusDashboard}

  @current_task_relative_path Path.join([".symphony", "current-task.json"])
  @current_task_max_bytes 65_536
  @current_task_stale_after_seconds 10 * 60

  @spec state_payload(GenServer.name(), timeout()) :: map()
  def state_payload(orchestrator, snapshot_timeout_ms) do
    generated_at = DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()

    case Orchestrator.snapshot(orchestrator, snapshot_timeout_ms) do
      %{} = snapshot ->
        %{
          generated_at: generated_at,
          counts: %{
            running: length(snapshot.running),
            retrying: length(snapshot.retrying)
          },
          running: Enum.map(snapshot.running, &running_entry_payload/1),
          retrying: Enum.map(snapshot.retrying, &retry_entry_payload/1),
          codex_totals: snapshot.codex_totals,
          rate_limits: snapshot.rate_limits
        }

      :timeout ->
        %{generated_at: generated_at, error: %{code: "snapshot_timeout", message: "Snapshot timed out"}}

      :unavailable ->
        %{generated_at: generated_at, error: %{code: "snapshot_unavailable", message: "Snapshot unavailable"}}
    end
  end

  @spec issue_payload(String.t(), GenServer.name(), timeout()) :: {:ok, map()} | {:error, :issue_not_found}
  def issue_payload(issue_identifier, orchestrator, snapshot_timeout_ms) when is_binary(issue_identifier) do
    case Orchestrator.snapshot(orchestrator, snapshot_timeout_ms) do
      %{} = snapshot ->
        running = Enum.find(snapshot.running, &(&1.identifier == issue_identifier))
        retry = Enum.find(snapshot.retrying, &(&1.identifier == issue_identifier))

        if is_nil(running) and is_nil(retry) do
          {:error, :issue_not_found}
        else
          {:ok, issue_payload_body(issue_identifier, running, retry)}
        end

      _ ->
        {:error, :issue_not_found}
    end
  end

  @spec refresh_payload(GenServer.name()) :: {:ok, map()} | {:error, :unavailable}
  def refresh_payload(orchestrator) do
    case Orchestrator.request_refresh(orchestrator) do
      :unavailable ->
        {:error, :unavailable}

      payload ->
        {:ok, Map.update!(payload, :requested_at, &DateTime.to_iso8601/1)}
    end
  end

  defp issue_payload_body(issue_identifier, running, retry) do
    workspace_path = workspace_path(issue_identifier, running, retry)
    worker_host = workspace_host(running, retry)
    workspace_evidence = workspace_evidence_payload(workspace_path, worker_host)
    current_task = current_task_payload(workspace_path, worker_host)

    %{
      issue_identifier: issue_identifier,
      issue_id: issue_id_from_entries(running, retry),
      status: issue_status(running, retry),
      workspace: %{
        path: workspace_path,
        host: worker_host,
        evidence: workspace_evidence
      },
      completion_gate: completion_gate(running, retry, workspace_evidence),
      current_task: current_task,
      attempts: %{
        restart_count: restart_count(retry),
        current_retry_attempt: retry_attempt(retry)
      },
      running: running && running_issue_payload(running),
      retry: retry && retry_issue_payload(retry),
      debug: issue_debug_payload(running, retry),
      logs: %{
        codex_session_logs: []
      },
      recent_events: (running && recent_events_payload(running)) || [],
      last_error: retry && retry.error,
      tracked: tracked_payload(current_task)
    }
  end

  defp issue_id_from_entries(running, retry),
    do: (running && running.issue_id) || (retry && retry.issue_id)

  defp restart_count(retry), do: max(retry_attempt(retry) - 1, 0)
  defp retry_attempt(nil), do: 0
  defp retry_attempt(retry), do: retry.attempt || 0

  defp issue_status(_running, nil), do: "running"
  defp issue_status(nil, _retry), do: "retrying"
  defp issue_status(_running, _retry), do: "running"

  defp running_entry_payload(entry) do
    workspace_path = Map.get(entry, :workspace_path)
    worker_host = Map.get(entry, :worker_host)
    workspace_evidence = workspace_evidence_payload(workspace_path, worker_host)

    %{
      issue_id: entry.issue_id,
      issue_identifier: entry.identifier,
      state: entry.state,
      worker_host: worker_host,
      workspace_path: workspace_path,
      workspace_evidence: workspace_evidence,
      completion_gate: completion_gate(entry, nil, workspace_evidence),
      current_task: current_task_payload(workspace_path, worker_host),
      session_id: entry.session_id,
      turn_count: Map.get(entry, :turn_count, 0),
      last_event: entry.last_codex_event,
      last_message: summarize_message(entry.last_codex_message),
      started_at: iso8601(entry.started_at),
      last_event_at: iso8601(entry.last_codex_timestamp),
      tokens: %{
        input_tokens: entry.codex_input_tokens,
        output_tokens: entry.codex_output_tokens,
        total_tokens: entry.codex_total_tokens
      }
    }
  end

  defp retry_entry_payload(entry) do
    workspace_path = Map.get(entry, :workspace_path)
    worker_host = Map.get(entry, :worker_host)
    workspace_evidence = workspace_evidence_payload(workspace_path, worker_host)

    %{
      issue_id: entry.issue_id,
      issue_identifier: entry.identifier,
      attempt: entry.attempt,
      due_at: due_at_iso8601(entry.due_in_ms),
      error: entry.error,
      worker_host: worker_host,
      workspace_path: workspace_path,
      workspace_evidence: workspace_evidence,
      completion_gate: completion_gate(nil, entry, workspace_evidence)
    }
  end

  defp running_issue_payload(running) do
    %{
      worker_host: Map.get(running, :worker_host),
      workspace_path: Map.get(running, :workspace_path),
      session_id: running.session_id,
      turn_count: Map.get(running, :turn_count, 0),
      state: running.state,
      started_at: iso8601(running.started_at),
      last_event: running.last_codex_event,
      last_message: summarize_message(running.last_codex_message),
      last_event_at: iso8601(running.last_codex_timestamp),
      tokens: %{
        input_tokens: running.codex_input_tokens,
        output_tokens: running.codex_output_tokens,
        total_tokens: running.codex_total_tokens
      }
    }
  end

  defp retry_issue_payload(retry) do
    %{
      attempt: retry.attempt,
      due_at: due_at_iso8601(retry.due_in_ms),
      error: retry.error,
      worker_host: Map.get(retry, :worker_host),
      workspace_path: Map.get(retry, :workspace_path)
    }
  end

  defp issue_debug_payload(running, retry) do
    %{
      last_event: (running && running.last_codex_event) || nil,
      last_event_at: running && iso8601(running.last_codex_timestamp),
      last_message: running && summarize_message(running.last_codex_message),
      tokens: issue_tokens(running),
      current_tool_call: current_tool_call(running),
      stall: stall_payload(running, retry)
    }
  end

  defp issue_tokens(nil), do: %{input_tokens: 0, output_tokens: 0, total_tokens: 0}

  defp issue_tokens(running) do
    %{
      input_tokens: running.codex_input_tokens,
      output_tokens: running.codex_output_tokens,
      total_tokens: running.codex_total_tokens
    }
  end

  defp current_tool_call(nil), do: nil

  defp current_tool_call(running) do
    running.last_codex_message
    |> unwrap_codex_message_payload()
    |> tool_name_from_payload()
  end

  defp stall_payload(running, retry) do
    timeout_ms = Config.settings!().codex.stall_timeout_ms

    %{
      timeout_ms: timeout_ms,
      last_activity_at: last_activity_at(running),
      elapsed_ms: stall_elapsed_ms(running),
      reason: stall_reason(retry)
    }
  end

  defp stall_reason(nil), do: nil
  defp stall_reason(retry), do: retry.error

  defp stall_elapsed_ms(nil), do: nil

  defp stall_elapsed_ms(running) do
    case last_activity_datetime(running) do
      %DateTime{} = timestamp -> max(0, DateTime.diff(DateTime.utc_now(), timestamp, :millisecond))
      _ -> nil
    end
  end

  defp last_activity_at(nil), do: nil
  defp last_activity_at(running), do: running |> last_activity_datetime() |> iso8601()

  defp last_activity_datetime(running) do
    Map.get(running, :last_codex_timestamp) || Map.get(running, :started_at)
  end

  defp workspace_path(issue_identifier, running, retry) do
    (running && Map.get(running, :workspace_path)) ||
      (retry && Map.get(retry, :workspace_path)) ||
      Path.join(Config.settings!().workspace.root, issue_identifier)
  end

  defp workspace_host(running, retry) do
    (running && Map.get(running, :worker_host)) || (retry && Map.get(retry, :worker_host))
  end

  defp recent_events_payload(running) do
    [
      %{
        at: iso8601(running.last_codex_timestamp),
        event: running.last_codex_event,
        message: summarize_message(running.last_codex_message)
      }
    ]
    |> Enum.reject(&is_nil(&1.at))
  end

  defp summarize_message(nil), do: nil
  defp summarize_message(message), do: StatusDashboard.humanize_codex_message(message)

  defp tracked_payload(nil), do: %{}
  defp tracked_payload(current_task), do: %{current_task: current_task}

  defp current_task_payload(nil, _worker_host), do: nil
  defp current_task_payload(_workspace_path, worker_host) when is_binary(worker_host), do: nil

  defp current_task_payload(workspace_path, _worker_host) do
    task_path = Path.join(workspace_path, @current_task_relative_path)

    with true <- File.regular?(task_path),
         {:ok, %{size: size, mtime: mtime}} when size <= @current_task_max_bytes <-
           File.stat(task_path, time: :posix),
         {:ok, encoded} <- File.read(task_path),
         {:ok, decoded} <- Jason.decode(encoded),
         %{} = current_task <- normalize_current_task(decoded, mtime) do
      current_task
    else
      _ -> nil
    end
  end

  defp normalize_current_task(decoded, mtime) when is_map(decoded) do
    %{
      status: "active",
      stale: current_task_stale?(mtime),
      target_type: string_value(decoded, "target_type"),
      target_title: string_value(decoded, "target_title"),
      target_url: string_value(decoded, "target_url"),
      phase: string_value(decoded, "phase"),
      summary: string_value(decoded, "summary"),
      files: string_list(decoded, "files"),
      updated_at: string_value(decoded, "updated_at")
    }
  end

  defp normalize_current_task(_decoded, _mtime), do: nil

  defp current_task_stale?(mtime) when is_integer(mtime) do
    System.system_time(:second) - mtime > @current_task_stale_after_seconds
  end

  defp current_task_stale?(_mtime), do: false

  defp string_value(map, key) do
    case Map.get(map, key) do
      value when is_binary(value) -> String.trim(value)
      _ -> nil
    end
  end

  defp string_list(map, key) do
    map
    |> Map.get(key, [])
    |> case do
      values when is_list(values) ->
        values
        |> Enum.filter(&is_binary/1)
        |> Enum.map(&String.trim/1)
        |> Enum.reject(&(&1 == ""))
        |> Enum.take(12)

      _ ->
        []
    end
  end

  defp completion_gate(_running, retry, _workspace_evidence) when not is_nil(retry) do
    %{
      state: "needs_attention",
      label: "Retrying after failure",
      detail: retry.error || "Waiting for the next retry window"
    }
  end

  defp completion_gate(_running, _retry, %{path: nil}) do
    %{
      state: "needs_attention",
      label: "No workspace yet",
      detail: "Worker has not reported a workspace path"
    }
  end

  defp completion_gate(_running, _retry, %{exists: false, path: path}) do
    %{
      state: "needs_attention",
      label: "Workspace missing",
      detail: path
    }
  end

  defp completion_gate(_running, _retry, %{git: %{available: true, dirty_count: dirty_count}})
       when dirty_count > 0 do
    %{
      state: "working",
      label: "Working changes",
      detail: "#{dirty_count} changed #{pluralize(dirty_count, "file")}"
    }
  end

  defp completion_gate(_running, _retry, %{git: %{available: true, clean: true, head: head}}) do
    %{
      state: "validating",
      label: "Workspace clean",
      detail: "HEAD #{head || "unknown"}"
    }
  end

  defp completion_gate(_running, _retry, %{git: %{available: false, reason: "remote_workspace"}}) do
    %{
      state: "running",
      label: "Remote workspace",
      detail: "Git evidence is not available from the local dashboard"
    }
  end

  defp completion_gate(_running, _retry, _workspace_evidence) do
    %{
      state: "running",
      label: "Running",
      detail: "Waiting for workspace git evidence"
    }
  end

  defp workspace_evidence_payload(path, worker_host) do
    exists? = is_binary(path) and File.dir?(path)

    %{
      path: path,
      exists: exists?,
      git: git_evidence_payload(path, worker_host, exists?)
    }
  end

  defp git_evidence_payload(_path, worker_host, _exists?) when is_binary(worker_host) do
    %{available: false, reason: "remote_workspace"}
  end

  defp git_evidence_payload(_path, _worker_host, false), do: nil
  defp git_evidence_payload(nil, _worker_host, _exists?), do: nil

  defp git_evidence_payload(path, _worker_host, true) do
    case git_command(path, ["rev-parse", "--is-inside-work-tree"]) do
      {:ok, "true"} ->
        status_lines = git_status_lines(path)
        dirty_files = status_lines |> Enum.reject(&String.starts_with?(&1, "## ")) |> Enum.take(12)
        dirty_count = length(dirty_files)

        %{
          available: true,
          branch: git_value(path, ["branch", "--show-current"]),
          head: git_value(path, ["rev-parse", "--short", "HEAD"]),
          last_commit: git_value(path, ["log", "-1", "--pretty=%s"]),
          status: Enum.find(status_lines, &String.starts_with?(&1, "## ")),
          clean: dirty_count == 0,
          dirty_count: dirty_count,
          dirty_files: dirty_files
        }

      {:ok, _} ->
        %{available: false, reason: "not_git_worktree"}

      {:error, reason} ->
        %{available: false, reason: reason}
    end
  end

  defp git_status_lines(path) do
    case git_command(path, ["status", "--short", "--branch"]) do
      {:ok, output} -> String.split(output, "\n", trim: true)
      {:error, _reason} -> []
    end
  end

  defp git_value(path, args) do
    case git_command(path, args) do
      {:ok, ""} -> nil
      {:ok, output} -> output
      {:error, _reason} -> nil
    end
  end

  defp git_command(path, args) do
    case System.cmd("git", ["-C", path | args], stderr_to_stdout: true) do
      {output, 0} -> {:ok, String.trim(output)}
      {output, _status} -> {:error, output |> String.trim() |> summarize_git_error()}
    end
  rescue
    _ -> {:error, "git_unavailable"}
  end

  defp summarize_git_error(""), do: "git_command_failed"

  defp summarize_git_error(error) do
    error
    |> String.split("\n", trim: true)
    |> List.first()
    |> then(&(&1 || "git_command_failed"))
  end

  defp pluralize(1, word), do: word
  defp pluralize(_count, word), do: word <> "s"

  defp unwrap_codex_message_payload(%{} = message) do
    cond do
      is_binary(map_value(message, ["method", :method])) -> message
      true -> map_value(message, ["payload", :payload]) || map_value(message, ["message", :message]) || message
    end
  end

  defp unwrap_codex_message_payload(message), do: message

  defp tool_name_from_payload(%{} = payload) do
    method = map_value(payload, ["method", :method])

    cond do
      method in ["item/tool/call", "tool/call"] ->
        map_path(payload, ["params", "tool"]) ||
          map_path(payload, ["params", "name"]) ||
          map_path(payload, [:params, :tool]) ||
          map_path(payload, [:params, :name])

      method in ["codex/event/mcp_tool_call_begin", "codex/event/mcp_tool_call_end"] ->
        map_path(payload, ["params", "msg", "tool"]) ||
          map_path(payload, ["params", "msg", "name"]) ||
          map_path(payload, ["params", "msg", "server"]) ||
          map_path(payload, [:params, :msg, :tool]) ||
          map_path(payload, [:params, :msg, :name]) ||
          map_path(payload, [:params, :msg, :server])

      true ->
        nil
    end
    |> blank_to_nil()
  end

  defp tool_name_from_payload(_payload), do: nil

  defp map_value(%{} = map, keys) when is_list(keys) do
    Enum.find_value(keys, fn key ->
      case Map.fetch(map, key) do
        {:ok, value} -> value
        :error -> nil
      end
    end)
  end

  defp map_value(_map, _keys), do: nil

  defp map_path(map, keys) when is_map(map) and is_list(keys) do
    Enum.reduce_while(keys, map, fn key, acc ->
      if is_map(acc) and Map.has_key?(acc, key) do
        {:cont, Map.fetch!(acc, key)}
      else
        {:halt, nil}
      end
    end)
  end

  defp map_path(_map, _keys), do: nil

  defp blank_to_nil(value) when is_binary(value) do
    trimmed = String.trim(value)
    if trimmed == "", do: nil, else: trimmed
  end

  defp blank_to_nil(_value), do: nil

  defp due_at_iso8601(due_in_ms) when is_integer(due_in_ms) do
    DateTime.utc_now()
    |> DateTime.add(div(due_in_ms, 1_000), :second)
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp due_at_iso8601(_due_in_ms), do: nil

  defp iso8601(%DateTime{} = datetime) do
    datetime
    |> DateTime.truncate(:second)
    |> DateTime.to_iso8601()
  end

  defp iso8601(_datetime), do: nil
end
