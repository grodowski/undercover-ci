# frozen_string_literal: true

require "rails_helper"
require "rake"

describe "coverage_reports:purge" do
  before(:context) { Rails.application.load_tasks unless Rake::Task.task_defined?("coverage_reports:purge") }

  let(:check) do
    installation = Installation.create!(installation_id: "123123")
    CoverageCheck.create!(installation:, head_sha: "old", repo: {full_name: "user/repo"}, created_at: 10.days.ago)
  end

  before do
    check.coverage_reports.attach(
      io: StringIO.new("x" * 2048), filename: "#{check.id}_b4c0n.lcov", content_type: "text/plain"
    )
  end

  def run_task(*)
    Rake::Task["coverage_reports:purge"].reenable
    Rake::Task["coverage_reports:purge"].invoke(*)
  end

  it "only counts reports with DRY_RUN" do
    stub_const("ENV", ENV.to_h.merge("DRY_RUN" => "1"))

    expect { run_task("7") }.to output(
      "Would purge 1 coverage reports (2 KB) from checks older than 7 days\n"
    ).to_stdout
    expect(check.reload.coverage_reports.size).to eq(1)
  end

  it "purges reports older than DAYS" do
    expect { run_task("7") }.to output(
      "Purged 1 coverage reports (2 KB) from checks older than 7 days\n"
    ).to_stdout
    expect(check.reload.coverage_reports).to be_empty
  end

  it "keeps reports within the default retention window" do
    expect { run_task }.to output(/Purged 0 coverage reports \(0 Bytes\) from checks older than 30 days/).to_stdout
    expect(check.reload.coverage_reports.size).to eq(1)
  end

  it "prints the files it failed to delete" do
    failed = Logic::PurgeCoverageReports::Result.new(reports: 1, bytes: 2048, failed_keys: ["k1"])
    allow(Logic::PurgeCoverageReports).to receive(:call).and_return(failed)

    expect { run_task("7") }.to output(/Failed to delete 1 files: k1/).to_stdout
  end

  it "aborts on an invalid DAYS" do
    expect { run_task("0") }.to raise_error(SystemExit).and output(/DAYS must be a positive integer/).to_stderr
  end
end
