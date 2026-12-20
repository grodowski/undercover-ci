# frozen_string_literal: true

require "ostruct"

module DataObjects
  CHECK_RUN_INFO_ATTRIBUTES = %i[
    full_name
    sha
    compare
    installation_id
    created_at
    payload
    state
    external_id
    last_ts
    nodes
    state_log
    failure_mode
    pull_request_number
    critical_paths
  ].freeze

  # TODO: consider refactoring into OpenStruct/Class with named attrs
  CheckRunInfo = Struct.new(*CHECK_RUN_INFO_ATTRIBUTES) do
    def self.from_webhook(payload)
      payload = OpenStruct.new(payload)
      installation_id = payload.installation["id"]
      full_name = payload.repository["full_name"]
      sha = payload.check_suite["head_sha"]
      compare = find_base_sha(payload)
      new(full_name, sha, compare, installation_id, nil, payload)
    end

    def self.from_coverage_check(db_check)
      new(
        db_check.repo_full_name,
        db_check.head_sha,
        db_check.base_sha.presence || db_check.default_branch,
        db_check.installation.installation_id,
        db_check.created_at,
        nil, # TODO: ~load repository and check_suite from jsonb columns
        db_check.state,
        db_check.id.to_s,
        db_check.state_log.last&.fetch("ts"),
        db_check.nodes, # TODO: wrap AR models with a dedicated read model
        db_check.state_log,
        db_check.failure_mode,
        db_check.pull_request_number,
        db_check.critical_paths
      )
    end

    def self.find_base_sha(payload)
      pr_base_sha = same_repo_pull_requests(payload.check_suite, payload.repository).dig(0, "base", "sha")
      if pr_base_sha
        pr_base_sha
      elsif payload.check_suite["head_branch"] != payload.repository["default_branch"]
        payload.repository["default_branch"]
      else
        # This used to be `payload.check_suite.fetch("before")` which didn't work
        # for force pushes, as the check suite delivered from GitHub kept the old base sha.
        "HEAD~1"
      end
    end

    # A check suite for a fork's branch also lists the upstream pull requests opened from that branch,
    # which belong to (and compare against) another repository
    def self.same_repo_pull_requests(check_suite, repository)
      check_suite.fetch("pull_requests", []).select { it.dig("base", "repo", "id") == repository["id"] }
    end

    def success?
      num_warnings.zero?
    end

    def num_warnings
      @num_warnings ||= nodes.flagged.size
    end

    # With the failure mode every warning already fails the check, so critical paths only apply to neutral checks
    def critical?(path)
      return false unless failure_mode == "neutral"

      (critical_paths || []).any? { File.fnmatch?(it, path, File::FNM_PATHNAME | File::FNM_EXTGLOB) }
    end

    def critical_warnings
      @critical_warnings ||= nodes.flagged.select { critical?(it.path) }
    end

    # When the current attempt started running, so GitHub's check duration leaves out the wait for coverage.
    # nil if the check never ran, or went back to waiting for coverage after it last did.
    def started_at
      log = Array(state_log)
      start = log.rindex { log_value(it, "to") == "in_progress" }
      return unless start
      return if log.drop(start + 1).any? { log_value(it, "to").in?(%w[created awaiting_coverage queued]) }

      log_value(log[start], "ts")
    end

    def error_message
      return unless state == :canceled

      failed_transition = state_log.find { it["to"] == "canceled" }
      failed_transition["via"] if failed_transition
    end

    alias_method :to_s, :inspect

    private

    # Entries appended in this process have symbol keys until the record is reloaded
    def log_value(entry, key)
      (entry[key] || entry[key.to_sym])&.to_s
    end
  end
end
