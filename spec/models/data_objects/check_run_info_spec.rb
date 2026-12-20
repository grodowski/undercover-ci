# frozen_string_literal: true

require "rails_helper"

describe DataObjects::CheckRunInfo do
  describe "guesses the base_sha from the payload" do
    it "prefers the first pull request base available" do
      payload = OpenStruct.new(
        "action" => "requested",
        "check_suite" => {
          "head_sha" => "head_commit",
          "head_branch" => "feature_branch",
          "before" => "before_commit",
          "pull_requests" => [
            {"base" => {"ref" => "master", "sha" => "pr_base_commit", "repo" => {"id" => 1}}}
          ]
        },
        "repository" => {
          "id" => 1,
          "default_branch" => "master"
        }
      )

      expect(described_class.find_base_sha(payload)).to eq("pr_base_commit")
    end

    it "ignores an upstream pull request opened from a fork's default branch" do
      payload = OpenStruct.new(
        "action" => "requested",
        "check_suite" => {
          "head_sha" => "head_commit",
          "head_branch" => "master",
          "before" => "before_commit",
          "pull_requests" => [
            {"number" => 62, "base" => {"ref" => "master", "sha" => "upstream_commit", "repo" => {"id" => 2}}}
          ]
        },
        "repository" => {
          "id" => 1,
          "default_branch" => "master"
        }
      )

      expect(described_class.find_base_sha(payload)).to eq("HEAD~1")
    end

    it "falls back to repository base branch" do
      payload = OpenStruct.new(
        "action" => "requested",
        "check_suite" => {
          "head_sha" => "head_commit",
          "head_branch" => "feature_branch",
          "before" => "before_commit",
          "pull_requests" => []
        },
        "repository" => {
          "default_branch" => "master"
        }
      )

      expect(described_class.find_base_sha(payload)).to eq("master")
    end

    it "uses previous commit if head_sha is on repository default branch" do
      payload = OpenStruct.new(
        "action" => "requested",
        "check_suite" => {
          "head_sha" => "head_commit",
          "head_branch" => "master",
          "before" => "before_commit",
          "pull_requests" => []
        },
        "repository" => {
          "default_branch" => "master"
        }
      )

      expect(described_class.find_base_sha(payload)).to eq("HEAD~1")
    end
  end

  describe "#critical?" do
    let(:run) { described_class.new }

    it "is false without critical paths" do
      expect(run.critical?("app/models/billing/invoice.rb")).to be false
    end

    it "matches paths relative to the repository root" do
      run.failure_mode = "neutral"
      run.critical_paths = ["app/models/billing/**/*", "lib/{auth,payments}/*.rb"]

      expect(run.critical?("app/models/billing/invoice.rb")).to be true
      expect(run.critical?("app/models/billing/stripe/charge.rb")).to be true
      expect(run.critical?("lib/auth/token.rb")).to be true
      expect(run.critical?("lib/payments/card.rb")).to be true
      expect(run.critical?("lib/payments/stripe/card.rb")).to be false
      expect(run.critical?("lib/mailers/receipt.rb")).to be false
      expect(run.critical?("apps/dash/app/models/billing/invoice.rb")).to be false
    end

    it "ignores critical paths outside the neutral failure mode" do
      run.failure_mode = "failure"
      run.critical_paths = ["app/models/billing/**/*"]

      expect(run.critical?("app/models/billing/invoice.rb")).to be false
    end
  end

  describe "#started_at" do
    def run_with_log(state_log)
      described_class.new.tap { it.state_log = state_log }
    end

    it "is the time the check last started running, leaving out the wait for coverage" do
      run = run_with_log(
        [
          {"from" => "created", "to" => "awaiting_coverage", "ts" => "2020-02-02T16:00:00Z"},
          {"from" => "awaiting_coverage", "to" => "queued", "ts" => "2020-02-02T16:25:00Z"},
          {"from" => "queued", "to" => "in_progress", "ts" => "2020-02-02T16:28:00Z"},
          {"from" => "in_progress", "to" => "complete", "ts" => "2020-02-02T16:29:00Z"}
        ]
      )

      expect(run.started_at).to eq("2020-02-02T16:28:00Z")
    end

    it "takes the latest attempt of a restarted check" do
      run = run_with_log(
        [
          {"from" => "queued", "to" => "in_progress", "ts" => "2020-02-02T16:10:00Z"},
          {"from" => "in_progress", "to" => "awaiting_coverage", "ts" => "2020-02-02T16:11:00Z"},
          {"from" => "awaiting_coverage", "to" => "queued", "ts" => "2020-02-02T16:40:00Z"},
          {"from" => "queued", "to" => "in_progress", "ts" => "2020-02-02T16:41:00Z"}
        ]
      )

      expect(run.started_at).to eq("2020-02-02T16:41:00Z")
    end

    it "is nil when the check went back to waiting for coverage after it ran" do
      run = run_with_log(
        [
          {"from" => "queued", "to" => "in_progress", "ts" => "2020-02-02T16:10:00Z"},
          {"from" => "in_progress", "to" => "awaiting_coverage", "ts" => "2020-02-02T16:11:00Z"},
          {"from" => "awaiting_coverage", "to" => "canceled", "ts" => "2020-02-02T18:11:00Z"}
        ]
      )

      expect(run.started_at).to be_nil
    end

    it "is nil when the check never ran" do
      waiting = run_with_log([{"from" => "created", "to" => "awaiting_coverage", "ts" => "2020-02-02T16:00:00Z"}])

      expect(waiting.started_at).to be_nil
      expect(run_with_log(nil).started_at).to be_nil
    end

    it "reads entries logged in this process, before the record is reloaded" do
      run = run_with_log([{from: :queued, to: :in_progress, ts: "2020-02-02T16:28:00Z", via: nil}])

      expect(run.started_at).to eq("2020-02-02T16:28:00Z")
    end
  end
end
