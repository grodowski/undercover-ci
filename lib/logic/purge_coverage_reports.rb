# frozen_string_literal: true

module Logic
  # Deletes uploaded coverage reports (ActiveStorage blobs, the S3 bucket in production) of checks
  # created before the retention window. A report is read once by RunnerJob, then only by the
  # checks API (GET /v1/checks/:sha/coverage), so nothing needs it after a check has finished.
  #
  # Works in batches: rows are deleted in one transaction, then the files are deleted with one
  # S3 DeleteObjects request per batch. A failed file delete leaves an orphaned object rather
  # than a blob row pointing to a missing file.
  class PurgeCoverageReports
    include ClassLoggable

    RETENTION_DAYS = ENV.fetch("COVERAGE_REPORT_RETENTION_DAYS", 30).to_i
    BATCH_SIZE = 1000 # the most keys one S3 DeleteObjects request takes

    Result = Struct.new(:reports, :bytes, :failed_keys)

    def self.call(...)
      new(...).call
    end

    def self.expired_attachments(cutoff)
      ActiveStorage::Attachment
        .where(record_type: "CoverageCheck", name: "coverage_reports")
        .where(record_id: CoverageCheck.where(created_at: ...cutoff).select(:id))
    end

    attr_reader :cutoff, :dry_run, :batch_size

    def initialize(retention_days: RETENTION_DAYS, dry_run: false, batch_size: BATCH_SIZE)
      raise ArgumentError, "retention_days must be positive" unless retention_days.to_i.positive?

      @cutoff = retention_days.to_i.days.ago.beginning_of_day
      @dry_run = dry_run
      @batch_size = batch_size
    end

    def call
      result = Result.new(reports: 0, bytes: 0, failed_keys: [])
      self.class.expired_attachments(cutoff).in_batches(of: batch_size) do |attachments|
        attachment_ids, blob_ids = attachments.pluck(:id, :blob_id).transpose
        blobs = ActiveStorage::Blob.where(id: blob_ids).to_a
        result.reports += attachment_ids.size
        result.bytes += blobs.sum(&:byte_size)
        next if dry_run

        result.failed_keys += purge(attachment_ids, blobs)
      end
      log "#{dry_run ? 'would purge' : 'purged'} #{result.reports} reports, #{result.bytes} bytes, " \
          "created before #{cutoff.to_date}, failed file deletes: #{result.failed_keys.size}"
      result
    end

    private

    # Returns the keys of files that could not be deleted
    def purge(attachment_ids, blobs)
      shared_blob_ids = ActiveStorage::Attachment.where(blob_id: blobs.map(&:id))
                                                 .where.not(id: attachment_ids).distinct.pluck(:blob_id)
      blobs = blobs.reject { |blob| shared_blob_ids.include?(blob.id) }

      ActiveStorage::Blob.transaction do
        ActiveStorage::Attachment.where(id: attachment_ids).delete_all
        ActiveStorage::Blob.where(id: blobs.map(&:id)).delete_all
      end

      blobs.group_by(&:service_name).values.flat_map do |service_blobs|
        delete_files(service_blobs.first.service, service_blobs.map(&:key))
      end
    end

    def delete_files(service, keys)
      return delete_s3_objects(service.bucket, keys) if service.respond_to?(:bucket)

      keys.each { |key| service.delete(key) }
      []
    end

    def delete_s3_objects(bucket, keys)
      response = bucket.delete_objects(delete: {objects: keys.map { |key| {key:} }, quiet: true})
      response.errors.each { |error| log("failed to delete #{error.key}: #{error.code}", :warn) }
      response.errors.map(&:key)
    end
  end
end
