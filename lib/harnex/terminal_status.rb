require "json"
require "time"

module Harnex
  module TerminalStatus
    module_function

    def resolve(id:, repo_root: Dir.pwd)
      normalized_id = Harnex.normalize_id(id)
      root = File.expand_path(repo_root.to_s.empty? ? Dir.pwd : repo_root)

      latest_summary = nil
      latest_history = nil

      # A fenced run can deliberately use global history even when the
      # repo already has a local stream. Only explicitly routed rows in
      # global history may compete with local rows (not legacy mirrors).
      history_paths(root).each_with_index do |path, index|
        supplemental = index.positive?
        summary, history = begin
          scan_dispatch_path(path, normalized_id, root: root, routed_only: supplemental)
        rescue StandardError
          raise unless supplemental

          next
        end
        latest_summary = summary if newer_summary?(summary, latest_summary)
        latest_history = history if newer_history?(history, latest_history)
      end

      return build_from_summary(latest_summary, root) if latest_summary
      return build_from_history(latest_history, root) if latest_history

      nil
    end

    def unknown(id:, repo_root: Dir.pwd)
      {
        "id" => Harnex.normalize_id(id),
        "repo_root" => File.expand_path(repo_root.to_s.empty? ? Dir.pwd : repo_root),
        "state" => "unknown",
        "process_state" => "unknown",
        "terminal" => false,
        "task_complete" => false,
        "task_failed" => false,
        "done" => false,
        "work_state" => "unknown",
        "outcome_class" => nil,
        "artifact_report_status" => nil,
        "exit" => nil,
        "exit_code" => nil,
        "started_at" => nil,
        "ended_at" => nil,
        "source" => "none"
      }
    end

    def history_paths(repo_root)
      paths = []
      local = DispatchHistory.path_for(repo_root)
      paths << local if File.file?(local)
      global = DispatchHistory.global_path
      paths << global if global != local && File.file?(global)
      paths
    rescue StandardError
      paths
    end

    def scan_dispatch_path(path, id, root: nil, routed_only: false)
      summary_record = nil
      history_record = nil

      DispatchHistory.each_record(path) do |record|
        next unless record.is_a?(Hash)
        next if DispatchHistory.start_record?(record)
        meta = record["meta"].is_a?(Hash) ? record["meta"] : {}
        next unless record["id"].to_s == id || meta["id"].to_s == id

        if record["dispatch_history_path"]
          recorded = DispatchHistory.expand_portable_path(record["dispatch_history_path"])
          repo = DispatchHistory.expand_portable_path(meta["repo"].to_s)
          next unless recorded == path && (!root || Harnex.canonical_repo_root(repo) == Harnex.canonical_repo_root(root))
        elsif routed_only
          next
        end

        # Branch on record_type first: a v2 end row carries both the thin
        # envelope and the rich sections, so it resolves as summary and
        # history in one shot — never double-counted via the legacy
        # duck-types below, which stay for pre-v2 files.
        if record["record_type"] == "dispatch_end"
          next unless record["id"].to_s == id

          history_record = record
          summary_record = record if summary_record?(record)
        elsif summary_record?(record) && record.dig("meta", "id").to_s == id
          summary_record = record
        elsif history_record?(record) && record["id"].to_s == id
          history_record = record
        end
      end

      [summary_record, history_record]
    rescue Errno::ENOENT
      [nil, nil]
    end

    def summary_record?(record)
      record["meta"].is_a?(Hash) && record["actual"].is_a?(Hash)
    end

    # Legacy thin end rows predate record_type.
    def history_record?(record)
      record["schema_version"] == 1 && record.key?("status")
    end

    def newer_summary?(candidate, current)
      return false unless candidate
      return true unless current

      summary_time(candidate) >= summary_time(current)
    end

    def newer_history?(candidate, current)
      return false unless candidate
      return true unless current

      history_time(candidate) >= history_time(current)
    end

    def summary_time(record)
      parse_time(record.dig("meta", "ended_at")) || parse_time(record.dig("meta", "started_at")) || Time.at(0)
    end

    def history_time(record)
      parse_time(record["ended_at"]) || parse_time(record["started_at"]) || Time.at(0)
    end

    def parse_time(value)
      Time.iso8601(value.to_s)
    rescue ArgumentError
      nil
    end

    def build_from_summary(record, fallback_repo_root)
      meta = record["meta"] || {}
      actual = record["actual"] || {}
      outcome = record["outcome"] || {}
      state = classify_summary_state(actual)
      task_complete = !!actual["task_complete"]
      task_failed = state == "failed" && !task_complete
      terminal = state != "unknown"
      {
        "id" => meta["id"].to_s,
        "repo_root" => DispatchHistory.expand_portable_path(meta["repo"] || fallback_repo_root),
        "state" => state,
        "process_state" => Harnex.process_state_for(state, terminal: terminal),
        "terminal" => terminal,
        "task_complete" => task_complete,
        "task_failed" => task_failed,
        "done" => Harnex.work_done_for(state, task_complete: task_complete),
        "work_state" => Harnex.work_state_for(state, task_complete: task_complete),
        "outcome_class" => blank_to_nil(outcome["class"]),
        "artifact_report_status" => blank_to_nil(outcome["report_status"]),
        "activity" => record["activity"],
        "stop" => record["stop"],
        "runtime_budget" => record["runtime_budget"],
        "exit" => blank_to_nil(actual["exit"]),
        "exit_code" => actual["exit_code"],
        "started_at" => meta["started_at"],
        "ended_at" => meta["ended_at"],
        "source" => "dispatch_end"
      }
    end

    def classify_summary_state(actual)
      exit = actual["exit"].to_s
      exit_code = actual["exit_code"]

      return "completed" if exit == "success"
      return "completed" if exit.empty? && exit_code == 0
      return "failed" unless exit.empty? && exit_code.nil?

      "unknown"
    end

    def build_from_history(record, fallback_repo_root)
      status = record["status"].to_s
      state =
        case status
        when "completed"
          "completed"
        when "failed", "timeout", "killed"
          "failed"
        else
          "unknown"
        end
      task_complete = record["terminal_event"].to_s == "task_complete"
      task_failed = record["terminal_event"].to_s == "task_failed" || (state == "failed" && !task_complete)
      terminal = state != "unknown"
      {
        "id" => record["id"].to_s,
        "repo_root" => fallback_repo_root,
        "state" => state,
        "process_state" => Harnex.process_state_for(state, terminal: terminal),
        "terminal" => terminal,
        "task_complete" => task_complete,
        "task_failed" => task_failed,
        "done" => Harnex.work_done_for(state, task_complete: task_complete),
        "work_state" => Harnex.work_state_for(state, task_complete: task_complete),
        "outcome_class" => nil,
        "artifact_report_status" => nil,
        "exit" => history_exit(status),
        "exit_code" => nil,
        "started_at" => record["started_at"],
        "ended_at" => record["ended_at"],
        "source" => "dispatch_history"
      }
    end

    def history_exit(status)
      case status
      when "completed"
        "success"
      when "timeout"
        "timeout"
      when "killed"
        "killed"
      when "failed"
        "failure"
      else
        nil
      end
    end

    def blank_to_nil(value)
      text = value.to_s
      text.empty? ? nil : text
    end
  end
end
