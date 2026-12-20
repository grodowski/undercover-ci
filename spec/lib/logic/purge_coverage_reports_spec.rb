# frozen_string_literal: true

require "rails_helper"

describe Logic::PurgeCoverageReports do
  let(:installation) { Installation.create!(installation_id: "123123") }
  let!(:old_check) { create_check("old", 31.days.ago, :complete) }
  let!(:recent_check) { create_check("recent", 2.days.ago, :complete) }

  def create_check(sha, created_at, state)
    check = CoverageCheck.create!(installation:, head_sha: sha, state:, repo: {full_name: "user/repo"}, created_at:)
    check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"), filename: "#{check.id}_b4c0n.lcov", content_type: "text/plain"
    )
    check
  end

  def stored?(blob)
    ActiveStorage::Blob.service.exist?(blob.key)
  end

  it "purges reports of checks created before the retention window, rows and files" do
    old_blob = old_check.coverage_reports.last.blob
    recent_blob = recent_check.coverage_reports.last.blob

    result = described_class.call(retention_days: 30)

    expect(result.reports).to eq(1)
    expect(result.bytes).to eq(old_blob.byte_size)
    expect(result.failed_keys).to be_empty
    expect(old_check.reload.coverage_reports).to be_empty
    expect(ActiveStorage::Blob.exists?(old_blob.id)).to be(false)
    expect(stored?(old_blob)).to be(false)
    expect(recent_check.reload.coverage_reports.size).to eq(1)
    expect(stored?(recent_blob)).to be(true)
  end

  it "purges every report of a check and of checks in any state" do
    old_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"), filename: "#{old_check.id}_again.lcov", content_type: "text/plain"
    )
    stuck_check = create_check("stuck", 40.days.ago, :in_progress)

    result = described_class.call(retention_days: 30, batch_size: 2)

    expect(result.reports).to eq(3)
    expect(old_check.reload.coverage_reports).to be_empty
    expect(stuck_check.reload.coverage_reports).to be_empty
  end

  it "only counts reports in a dry run" do
    old_blob = old_check.coverage_reports.last.blob

    result = described_class.call(retention_days: 30, dry_run: true)

    expect(result.reports).to eq(1)
    expect(result.bytes).to eq(old_blob.byte_size)
    expect(old_check.reload.coverage_reports.size).to eq(1)
    expect(stored?(old_blob)).to be(true)
  end

  it "keeps a blob that is still attached to a record outside the window" do
    shared_blob = old_check.coverage_reports.last.blob
    recent_check.coverage_reports.attach(shared_blob)

    described_class.call(retention_days: 30)

    expect(old_check.reload.coverage_reports).to be_empty
    expect(ActiveStorage::Blob.exists?(shared_blob.id)).to be(true)
    expect(stored?(shared_blob)).to be(true)
  end

  it "deletes S3 objects in one request per batch and returns the keys it failed to delete" do
    old_key = old_check.coverage_reports.last.blob.key
    bucket = double("Aws::S3::Bucket")
    service = double("S3Service", bucket:)
    allow(ActiveStorage::Blob.services).to receive(:fetch).and_return(service)
    error = double(key: old_key, code: "AccessDenied")
    expect(bucket).to receive(:delete_objects)
      .with(delete: {objects: [{key: old_key}], quiet: true})
      .and_return(double(errors: [error]))

    result = described_class.call(retention_days: 30)

    expect(result.failed_keys).to eq([old_key])
    expect(old_check.reload.coverage_reports).to be_empty
  end

  it "rejects a retention window that is not positive" do
    expect { described_class.new(retention_days: 0) }.to raise_error(ArgumentError)
  end
end
