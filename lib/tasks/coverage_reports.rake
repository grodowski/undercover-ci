# frozen_string_literal: true

namespace :coverage_reports do
  desc "Delete uploaded coverage reports of checks older than DAYS (default: COVERAGE_REPORT_RETENTION_DAYS or 30). " \
       "DRY_RUN=1 only counts them: coverage_reports:purge[DAYS]"
  task :purge, %i[days] => :environment do |_task, args|
    days = Integer(args[:days] || Logic::PurgeCoverageReports::RETENTION_DAYS, exception: false)
    abort "DAYS must be a positive integer" unless days&.positive?

    dry_run = ENV["DRY_RUN"].present?
    result = Logic::PurgeCoverageReports.call(retention_days: days, dry_run:)

    verb = dry_run ? "Would purge" : "Purged"
    puts "#{verb} #{result.reports} coverage reports " \
         "(#{ActiveSupport::NumberHelper.number_to_human_size(result.bytes)}) from checks older than #{days} days"
    failed = result.failed_keys
    puts "Failed to delete #{failed.size} files: #{failed.first(20).join(', ')}" if failed.any?
  end
end
