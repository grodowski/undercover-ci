# frozen_string_literal: true

module V1
  class ChecksController < ApiController
    before_action :authenticate_api_token
    before_action :find_coverage_check

    def show
      render(
        json: @coverage_check.as_json(
          only: %i[id head_sha base_sha state state_log],
          methods: :repo_full_name
        ),
        status: :ok
      )
    end

    def download_report
      report = @coverage_check.coverage_reports.last
      return render_report_gone unless report

      if Rails.application.config.active_storage.service.in? %i[local test]
        redirect_to url_for(report)
      else
        redirect_to report.url, allow_other_host: true # presigned S3 url
      end
    end

    private

    # never uploaded, or purged by coverage_reports:purge after the retention window
    def render_report_gone
      render json: {
        error: "No coverage report for #{@coverage_check.head_sha}, reports are kept for " \
               "#{Logic::PurgeCoverageReports::RETENTION_DAYS} days"
      }, status: :not_found
    end

    def find_coverage_check
      @coverage_check = current_api_user.coverage_checks.find_by!(head_sha: params[:sha])
    end
  end
end
