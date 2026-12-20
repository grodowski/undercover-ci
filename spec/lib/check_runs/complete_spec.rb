# frozen_string_literal: true

require "rails_helper"

describe CheckRuns::Complete do
  describe "#format_lines" do
    it "formats lines" do
      obj = described_class.new(nil)

      expect(obj.format_lines([1])).to eq([1])
      expect(obj.format_lines([1, 2, 3])).to eq([1..3])
      expect(obj.format_lines([1, 3, 4])).to eq([1, 3..4])
      expect(obj.format_lines([1, 2, 4])).to eq([1..2, 4])
      expect(obj.format_lines([1, 2, 4])).to eq([1..2, 4])
      expect(obj.format_lines([1, 2, 4, 6, 2, 1, 2, 3])).to eq([1..2, 4, 6, 2, 1..3])
    end
  end

  it "transforms Undercover::Result into annotations" do
    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci",
      "abc123",
      "installation-1",
      nil,
      "2020-02-02T16:13:22Z",
      nil,
      :complete,
      1337,
      "2020-02-02T16:20:47Z",
      check_run_fixture.nodes
    )
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    expected_text = <<~TEXT.chomp
      Revision `abc123` has modified the following 3 code locations. Results marked with ⚠️ have untested lines added or changed in this commit, look into them!

      file | name | coverage | branches
      :--- | :--- | ---: | ---:
      spec/fixtures/application_record.rb | ⚠️ instance method `method` | 0.0 | 2/4
      spec/fixtures/application_record.rb | ⚠️ instance method `method` | 0.0 | 2/4
      spec/fixtures/application_record.rb | instance method `method` | 1.0 | 2/4
    TEXT

    expected_output = hash_including(
      summary: "🚨 UndercoverCI has detected 2 warnings in this changeset.",
      text: expected_text,
      annotations: [
        {
          path: "spec/fixtures/application_record.rb",
          start_line: 1,
          end_line: 6,
          annotation_level: "warning",
          title: "Untested instance method",
          message: "Instance method `method` is missing coverage for lines 3..5 (node coverage: 0.25)." \
                   "\nMissing branch coverage found in lines 4..5.",
          raw_details: "1: test_line hits: n/a\n" \
                       "2: test_line hits: 1\n" \
                       "3: test_line hits: 0\n" \
                       "4: test_line hits: 0 branches: 1/2\n" \
                       "5: test_line hits: 0 branches: 1/2\n" \
                       "6: test_line hits: n/a"
        },
        {
          path: "spec/fixtures/application_record.rb",
          start_line: 1,
          end_line: 6,
          annotation_level: "warning",
          title: "Untested instance method",
          message: "Instance method `method` is missing coverage for lines 3..5 (node coverage: 0.25)." \
                   "\nMissing branch coverage found in line 4.",
          raw_details: "1: test_line hits: n/a\n" \
                       "2: test_line hits: 1\n" \
                       "3: test_line hits: 0\n" \
                       "4: test_line hits: 0 branches: 1/2\n" \
                       "5: test_line hits: 0 branches: 2/2\n" \
                       "6: test_line hits: n/a"
        }
      ]
    )

    run.state_log = [
      {"from" => "awaiting_coverage", "to" => "queued", "ts" => "2020-02-02T16:19:01Z"},
      {"from" => "queued", "to" => "in_progress", "ts" => "2020-02-02T16:20:47Z"}
    ]
    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github)
      .to have_received(:post) do |path, payload|
        expect(path).to eq("/repos/grodowski/undercover-ci/check-runs")
        expect(payload[:external_id]).to eq(1337)
        expect(payload[:conclusion]).to eq("failure")
        expect(payload[:status]).to eq("completed")
        expect(payload[:started_at]).to eq("2020-02-02T16:20:47Z")
        expect(Time.iso8601(payload[:completed_at])).to be_within(5.seconds).of(Time.now)
        expect(payload[:details_url]).to eq("https://undercover-ci.com/checks/1337")
        expect(payload[:output]).to match(expected_output)
      end
  end

  it "respects failure mode configured by the check run object" do
    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci",
      "abc123",
      "installation-1",
      nil,
      "2020-02-02T16:13:22Z",
      nil,
      :complete,
      1337,
      "2020-02-02T16:20:47Z",
      check_run_fixture.nodes
    )
    run.failure_mode = "neutral"
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github)
      .to have_received(:post) do |path, payload|
        expect(payload[:conclusion]).to eq("neutral")
        expect(path).to eq("/repos/grodowski/undercover-ci/check-runs")
        expect(payload[:external_id]).to eq(1337)
        expect(payload[:status]).to eq("completed")
        expect(Time.iso8601(payload[:completed_at])).to be_within(5.seconds).of(Time.now)
        expect(payload[:details_url]).to eq("https://undercover-ci.com/checks/1337")
      end
  end

  describe "critical paths" do
    let(:check) { check_run_fixture }
    let(:run) do
      DataObjects::CheckRunInfo.new(
        "grodowski/undercover-ci", "abc123", "installation-1", nil,
        "2020-02-02T16:13:22Z", nil, :complete, 1337, "2020-02-02T16:20:47Z", check.nodes
      )
    end
    let(:dummy_github) { instance_spy(Octokit::Client) }

    def post_payload
      check_run_complete = described_class.new(run)
      allow(dummy_github).to receive_message_chain(:last_response, :status)
      allow(check_run_complete).to receive(:installation_api_client) { dummy_github }
      check_run_complete.post(undercover_report_fixture)
      payload = nil
      expect(dummy_github).to have_received(:post) { |_, p| payload = p }
      payload
    end

    it "keeps the neutral failure mode when no warning is in a critical path" do
      run.failure_mode = "neutral"
      run.critical_paths = ["app/models/billing/**/*"]

      payload = post_payload

      expect(payload[:conclusion]).to eq("neutral")
      expect(payload[:output][:summary]).to eq("🚨 UndercoverCI has detected 2 warnings in this changeset.")
      expect(payload[:output][:annotations].pluck(:annotation_level)).to eq(%w[warning warning])
      expect(payload[:output][:text]).not_to include("(critical)")
    end

    it "fails a neutral check when a warning is in a critical path" do
      run.failure_mode = "neutral"
      run.critical_paths = ["spec/**/*.rb"]

      payload = post_payload

      expect(payload[:conclusion]).to eq("failure")
      expect(payload[:output][:summary]).to eq(
        "🚨 UndercoverCI has detected 2 warnings in this changeset, 2 in critical paths."
      )
      expect(payload[:output][:annotations].pluck(:annotation_level)).to eq(%w[failure failure])
      expect(payload[:output][:text]).to include(
        "look into them! Warnings marked (critical) match a critical path and fail the check."
      )
      expect(payload[:output][:text]).to include(
        "spec/fixtures/application_record.rb | ⚠️ instance method `method` (critical) | 0.0 | 2/4\n" \
        "spec/fixtures/application_record.rb | ⚠️ instance method `method` (critical) | 0.0 | 2/4\n" \
        "spec/fixtures/application_record.rb | instance method `method` | 1.0 | 2/4"
      )
    end

    it "counts and marks only the warnings in critical paths" do
      check.nodes.create!(
        node_type: "instance method", node_name: "charge", start_line: 1, end_line: 3,
        coverage: 0.0, flagged: true, path: "app/models/billing/invoice.rb"
      )
      run.failure_mode = "neutral"
      run.critical_paths = ["app/models/{billing,payments}/**/*"]

      payload = post_payload

      expect(payload[:conclusion]).to eq("failure")
      expect(payload[:output][:summary]).to eq(
        "🚨 UndercoverCI has detected 3 warnings in this changeset, 1 in critical paths."
      )
      expect(payload[:output][:annotations].pluck(:annotation_level)).to eq(%w[warning warning])
      expect(payload[:output][:text]).to include(
        "app/models/billing/invoice.rb | ⚠️ instance method `charge` (critical) | 0.0 |"
      )
      expect(payload[:output][:text]).to include("application_record.rb | ⚠️ instance method `method` | 0.0")
    end

    it "ignores covered nodes in critical paths" do
      check.nodes.where(flagged: true).destroy_all
      run.failure_mode = "neutral"
      run.critical_paths = ["spec/**/*.rb"]

      expect(post_payload[:conclusion]).to eq("success")
    end
  end

  it "responds with success conclusion with a successful check run" do
    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci",
      "abc123",
      "installation-1",
      nil,
      "2020-02-02T16:13:22Z",
      nil,
      :complete,
      1337,
      "2020-02-02T16:20:47Z",
      check_run_fixture(result: :passed).nodes
    )
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github)
      .to have_received(:post) do |path, payload|
        expect(payload[:conclusion]).to eq("success")
        expect(path).to eq("/repos/grodowski/undercover-ci/check-runs")
        expect(payload[:external_id]).to eq(1337)
        expect(payload[:status]).to eq("completed")
        expect(Time.iso8601(payload[:completed_at])).to be_within(5.seconds).of(Time.now)
        expect(payload[:details_url]).to eq("https://undercover-ci.com/checks/1337")
      end
  end

  it "retries on UnprocessableEntity and enqueues ExpireCheckJob on final failure" do
    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci",
      "abc123",
      "installation-1",
      nil,
      "2020-02-02T16:13:22Z",
      nil,
      :complete,
      1337,
      "2020-02-02T16:20:47Z",
      check_run_fixture.nodes
    )
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(dummy_github).to receive(:post).and_raise(Octokit::UnprocessableEntity)
    allow_any_instance_of(Octokit::UnprocessableEntity).to receive(:message) { "Only 65535 characters are allowed" }
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    expect(ExpireCheckJob).to receive(:perform_later).with(
      1337,
      "The check output exceeded GitHub's character limit, please inspect " \
      "the UndercoverCI dashboard directly"
    )

    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github).to have_received(:post).exactly(3).times
  end

  it "includes a truncation notice and link when nodes exceed MAX_TABLE_ROWS" do
    inst = Installation.create
    check = CoverageCheck.create!(installation: inst, state: :complete)
    (CheckRuns::Complete::MAX_TABLE_ROWS + 1).times do |i|
      check.nodes.create!(
        node_type: "instance method", node_name: "method_#{i}",
        start_line: i + 1, end_line: i + 1, coverage: 1.0, flagged: false,
        path: "app/models/foo.rb"
      )
    end

    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci", "abc123", "installation-1", nil,
      "2020-02-02T16:13:22Z", nil, :complete, check.id, "2020-02-02T16:20:47Z",
      check.nodes
    )
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github).to have_received(:post) do |_, payload|
      expect(payload[:output][:text]).to include("Showing the first #{CheckRuns::Complete::MAX_TABLE_ROWS} results")
      expect(payload[:output][:text]).to include("full report")
    end
  end

  describe "more warnings than annotations" do
    let(:dummy_github) { instance_spy(Octokit::Client, post: {id: 42}) }

    def post_with_warnings(count, critical: [])
      check = CoverageCheck.create!(installation: Installation.create, state: :complete)
      Node.insert_all(
        Array.new(count) do |i|
          {
            coverage_check_id: check.id,
            node_type: "instance method",
            node_name: "method_#{i}",
            start_line: i + 1,
            end_line: i + 1,
            coverage: 0.0,
            flagged: true,
            path: "app/models/foo.rb",
            created_at: Time.current,
            updated_at: Time.current
          }
        end
      )
      run = DataObjects::CheckRunInfo.new(
        "grodowski/undercover-ci", "abc123", "installation-1", nil,
        "2020-02-02T16:13:22Z", nil, :complete, check.id, "2020-02-02T16:20:47Z", check.nodes
      )
      allow(run).to receive(:critical?).and_return(*Array.new(count) { critical.include?(it) })
      check_run_complete = described_class.new(run)
      allow(dummy_github).to receive_message_chain(:last_response, :status)
      allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

      warnings = Array.new(count) { undercover_report_fixture.flagged_results.first }
      report = instance_double(
        Undercover::Report,
        all_results: warnings, flagged_results: warnings, globbed_out_files: [],
        erb_files_without_coverage: [], erb_parse_failures: []
      )
      check_run_complete.post(report)

      payload = nil
      expect(dummy_github).to have_received(:post) { |_, p| payload = p }
      payload
    end

    it "annotates every warning, appending batches of 50 to the check run" do
      payload = post_with_warnings(60)

      expect(payload[:output][:annotations].size).to eq(50)
      expect(payload[:output][:summary]).to eq("🚨 UndercoverCI has detected 60 warnings in this changeset.")
      expect(payload[:output][:text]).not_to include("annotated")
      expect(payload[:output][:text].scan("⚠️ instance method").size).to eq(60)
      expect(payload[:output][:text]).not_to include("Analysis stopped")
      expect(dummy_github).to have_received(:patch).once do |path, update|
        expect(path).to eq("/repos/grodowski/undercover-ci/check-runs/42")
        expect(update[:output].except(:annotations)).to eq(payload[:output].except(:annotations))
        expect(update[:output][:annotations].size).to eq(10)
      end
    end

    it "annotates critical warnings first" do
      payload = post_with_warnings(60, critical: [55])

      expect(payload[:output][:annotations].first[:annotation_level]).to eq("failure")
      expect(payload[:output][:annotations].drop(1).pluck(:annotation_level).uniq).to eq(["warning"])
    end

    it "keeps the completed check when appending annotations fails" do
      allow(dummy_github).to receive(:patch).and_raise(Octokit::UnprocessableEntity)
      allow(Sentry).to receive(:capture_exception)
      allow(ExpireCheckJob).to receive(:perform_later)

      post_with_warnings(60)

      expect(Sentry).to have_received(:capture_exception).with(Octokit::UnprocessableEntity)
      expect(ExpireCheckJob).not_to have_received(:perform_later)
      expect(dummy_github).to have_received(:post).once
    end

    it "says when the analysis limit was hit" do
      limit = Logic::RunUndercover::MAX_WARNINGS_LIMIT
      payload = post_with_warnings(limit)

      expect(payload[:output][:annotations].size).to eq(50)
      expect(payload[:output][:summary]).to eq(
        "🚨 UndercoverCI has detected #{limit} warnings in this changeset. " \
        "⚠️ Analysis stopped after #{limit} warnings, see the details below."
      )
      expect(payload[:output][:text]).to include(
        "⚠️ Analysis stopped after #{limit} warnings, so the rest of the diff was not checked."
      )
      expect(dummy_github).to have_received(:patch).exactly((limit - 50) / 50).times
    end
  end

  it "retries on InternalServerError, reports to Sentry, and enqueues ExpireCheckJob on final failure" do
    run = DataObjects::CheckRunInfo.new(
      "grodowski/undercover-ci",
      "abc123",
      "installation-1",
      nil,
      "2020-02-02T16:13:22Z",
      nil,
      :complete,
      1337,
      "2020-02-02T16:20:47Z",
      check_run_fixture.nodes
    )
    check_run_complete = described_class.new(run)

    dummy_github = instance_spy(Octokit::Client)
    allow(dummy_github).to receive_message_chain(:last_response, :status)
    allow(dummy_github).to receive(:post).and_raise(Octokit::InternalServerError)
    allow(check_run_complete).to receive(:installation_api_client) { dummy_github }

    expect(Sentry).to receive(:capture_exception).with(instance_of(Octokit::InternalServerError))
    expect(ExpireCheckJob).to receive(:perform_later).with(
      1337,
      "The check result failed to submit due to a service error (500)"
    )

    check_run_complete.post(undercover_report_fixture)

    expect(dummy_github).to have_received(:post).exactly(3).times
  end

  describe "skipped files" do
    let(:run) do
      DataObjects::CheckRunInfo.new(
        "grodowski/undercover-ci", "abc123", "installation-1", nil,
        "2020-02-02T16:13:22Z", nil, :complete, 1337, "2020-02-02T16:20:47Z",
        check_run_fixture(result: :passed).nodes
      )
    end
    let(:dummy_github) { instance_spy(Octokit::Client) }

    def post_output(report)
      check_run_complete = described_class.new(run)
      allow(dummy_github).to receive_message_chain(:last_response, :status)
      allow(check_run_complete).to receive(:installation_api_client) { dummy_github }
      check_run_complete.post(report)
      output = nil
      expect(dummy_github).to have_received(:post) do |_, payload|
        expect(payload[:conclusion]).to eq("success")
        output = payload[:output]
      end
      output
    end

    it "adds no note when nothing was skipped" do
      output = post_output(undercover_report_fixture)

      expect(output[:summary]).to eq("🚀 Ship it! UndercoverCI has detected 0 warnings in this changeset.")
      expect(output[:text]).not_to include("ℹ️")
    end

    it "explains ERB templates skipped for missing ERB coverage" do
      output = post_output(undercover_report_fixture(erb_files_without_coverage: ["app/views/a.html.erb"]))

      expect(output[:summary]).to eq(
        "🚀 Ship it! UndercoverCI has detected 0 warnings in this changeset. " \
        "ℹ️ Some changed files were not checked, see the details below."
      )
      expect(output[:text]).to eq(<<~TEXT.chomp)
        Revision `abc123` has modified the following 3 code locations.

        ℹ️ Skipped 1 ERB template: the coverage report has no ERB coverage. Add `enable_coverage(:eval)` to `SimpleCov.start` to check them.
        - `app/views/a.html.erb`

        file | name | coverage | branches
        :--- | :--- | ---: | ---:
      TEXT
    end

    it "lists ERB templates that could not be parsed" do
      output = post_output(undercover_report_fixture(erb_parse_failures: ["app/views/a.html.erb"]))

      expect(output[:summary]).to end_with("ℹ️ Some changed files were not checked, see the details below.")
      expect(output[:text]).to eq(<<~TEXT.chomp)
        Revision `abc123` has modified the following 3 code locations.

        ℹ️ Skipped 1 ERB template that could not be parsed.
        - `app/views/a.html.erb`

        file | name | coverage | branches
        :--- | :--- | ---: | ---:
      TEXT
    end

    it "ignores files rejected by the globs when other files were checked" do
      output = post_output(undercover_report_fixture(globbed_out_files: ["README.md", "config/a.yml"]))

      expect(output[:summary]).to eq("🚀 Ship it! UndercoverCI has detected 0 warnings in this changeset.")
      expect(output[:text]).not_to include("ℹ️")
    end

    it "ignores lockfiles, docs and specs rejected by the globs when nothing was checked" do
      report = undercover_report_fixture(
        globbed_out_files: ["Gemfile.lock", "README.md", "spec/a_spec.rb", "apps/dash/test/b_test.rb"],
        checked: false
      )
      output = post_output(report)

      expect(output[:summary]).to eq("🚀 Ship it! UndercoverCI has detected 0 warnings in this changeset.")
      expect(output[:text]).not_to include("ℹ️")
    end

    it "explains changed files rejected by the globs when nothing was checked" do
      report = undercover_report_fixture(globbed_out_files: ["lib/a.rb", "lib/b.rb"], checked: false)
      output = post_output(report)

      expect(output[:summary]).to end_with("ℹ️ Some changed files were not checked, see the details below.")
      expect(output[:text]).to eq(<<~TEXT.chomp)
        Revision `abc123` has modified the following 0 code locations.

        ℹ️ No changed files were checked. The include/exclude globs (`--include-files`/`--exclude-files`) excluded 2 changed files. Globs are matched relative to the directory SimpleCov covered.
        - `lib/a.rb`
        - `lib/b.rb`

        file | name | coverage | branches
        :--- | :--- | ---: | ---:
      TEXT
    end

    it "lists both notes and caps the paths" do
      erb = Array.new(5) { |i| "app/views/#{i}.html.erb" }
      output = post_output(
        undercover_report_fixture(erb_files_without_coverage: erb, globbed_out_files: ["lib/a.rb"], checked: false)
      )

      expect(output[:text]).to include("ℹ️ Skipped 5 ERB templates")
      expect(output[:text]).to include(
        "- `app/views/2.html.erb`\n- and 2 more\n\nℹ️ No changed files were checked."
      )
      expect(output[:text]).to include("excluded 1 changed file.")
      expect(output[:text]).not_to include("app/views/3.html.erb")
      expect(output[:text]).to include("- `lib/a.rb`")
    end
  end

  def check_run_fixture(result: :failed)
    mock_result = undercover_report_fixture.all_results.first
    mock_result_multi_line_branch_coverage = undercover_report_fixture.all_results[1]
    inst = Installation.create
    CoverageCheck.new(installation: inst, state: :complete).tap do |check|
      if result == :failed
        check.nodes = [
          Node.new(
            node_type: "instance method",
            node_name: "method",
            start_line: mock_result.first_line,
            end_line: mock_result.last_line,
            coverage: 1.0,
            flagged: false,
            path: mock_result.file_path
          ),
          Node.new(
            node_type: "instance method",
            node_name: "method",
            start_line: mock_result.first_line,
            end_line: mock_result.last_line,
            coverage: 0.0,
            flagged: true,
            path: mock_result.file_path
          ),
          Node.new(
            node_type: "instance method",
            node_name: "method",
            start_line: mock_result_multi_line_branch_coverage.first_line,
            end_line: mock_result_multi_line_branch_coverage.last_line,
            coverage: 0.0,
            flagged: true,
            path: mock_result_multi_line_branch_coverage.file_path
          )
        ]
        check.save!
      end
    end
  end

  def undercover_report_fixture(
    globbed_out_files: [],
    erb_files_without_coverage: [],
    erb_parse_failures: [],
    checked: true
  )
    mock_node = double(
      kind: :instance_method, human_name: "instance method", name: "method", first_line: 1, last_line: 6,
      source_lines_with_numbers: (1..6).zip(Array.new(6, "test_line")), empty_def?: false
    )

    mock_adapter_res = instance_double(
      "Undercover::LcovParser",
      coverage: [[2, 1], [3, 0], [4, 0], [5, 0], [4, 0, 1, 1], [4, 0, 2, 0], [5, 0, 1, 1], [5, 0, 2, 0]],
      skipped?: false
    )
    mock_adapter_res2 = instance_double(
      "Undercover::LcovParser",
      coverage: [[2, 1], [3, 0], [4, 0], [5, 0], [4, 0, 1, 1], [4, 0, 2, 0], [5, 0, 1, 1], [5, 0, 2, 1]],
      skipped?: false
    )

    results = [
      Undercover::Result.new(mock_node, mock_adapter_res, "spec/fixtures/application_record.rb"),
      Undercover::Result.new(mock_node, mock_adapter_res2, "spec/fixtures/application_record.rb"),
      Undercover::Result.new(mock_node, mock_adapter_res, "spec/fixtures/application_record.rb")
    ]
    results = [] unless checked
    instance_double(
      Undercover::Report,
      all_results: results, flagged_results: results[0..1], globbed_out_files:, erb_files_without_coverage:,
      erb_parse_failures:
    )
  end
end
