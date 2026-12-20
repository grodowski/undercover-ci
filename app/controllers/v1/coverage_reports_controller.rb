# frozen_string_literal: true

require "base64"
require "securerandom"

module V1
  class CoverageReportsController < ApiController
    include JsonFormatterValidation
    include CoverageUploadRateLimit
    include CoverageUploadParams

    LCOV_REMOVED_ERROR = "LCOV uploads are no longer supported. Upload the JSON report of " \
                         "SimpleCov::Formatter::Undercover with --simplecov instead: " \
                         "https://undercover-ci.com/docs#reporting"

    protect_from_forgery with: :null_session
    before_action :reject_lcov_upload, only: :create
    before_action :find_coverage_check
    before_action :check_subscription

    def create
      decoded = Base64.decode64(file_base64)

      if validate_input(decoded)
        begin
          @coverage_check.transaction do
            attach_report(StringIO.new(decoded))
            Logic::UpdateCoverageCheckState.new(@coverage_check).enqueue
            # Wait 5 seconds to let ActiveStorage process the attachment
            RunnerJob.set(wait: 5.seconds).perform_later(@coverage_check.id)
          end
        rescue Logic::StateTransisionError => _e
          return render_already_uploaded if @coverage_check.state.in?(%i[queued complete])

          @error_message = "Coverage check #{@coverage_check.id} has already completed. " \
                           "Please push a new commit to restart."
        end

        if @error_message
          Rails.logger.warn(
            "coverage_controller#create 422 coverage_check:#{@coverage_check.id} error: #{@error_message}"
          )
          render "shared/generic_error", format: :json, status: :unprocessable_content
        else
          head(:created)
        end
      else
        render "shared/generic_error", format: :json, status: :unprocessable_content
      end
    end

    def destroy
      ExpireCheckJob.perform_now(@coverage_check.id, ExpireCheckJob::SKIPPED_MESSAGE)
      head(:no_content)
    end

    private

    # Another CI run for the same commit got here first, e.g. a workflow on both push and pull_request
    def render_already_uploaded
      render json: {
        error: "Coverage for #{@coverage_check.head_sha} has already been uploaded to check #{@coverage_check.id}.",
        code: "already_uploaded"
      }, status: :unprocessable_content
    end

    # Old uploaders send file_type=lcov, or lcov_base64 without a file_type
    def reject_lcov_upload
      return unless params[:file_type].to_s == "lcov" || params.key?(:lcov_base64)

      @error_message = LCOV_REMOVED_ERROR
      render "shared/generic_error", format: :json, status: :unprocessable_content
    end

    def validate_input(decoded)
      validate_formatted_json(JSON.parse(decoded))
      true
    rescue JsonFormatterValidation::Invalid => e
      @error_message = e.message
      false
    rescue JSON::ParserError => e
      @error_message = "Invalid JSON format: #{e.message}"
      false
    end

    def attach_report(input_io)
      hex = SecureRandom.hex(2)
      @coverage_check.coverage_reports.attach(
        io: input_io,
        filename: "#{@coverage_check.id}_#{hex}.json",
        content_type: "application/json"
      )
    end

    def file_base64
      params.require(:file_base64)
    end

    def find_coverage_check
      repo_full_name, sha = params.require(%i[repo sha])
      pull_request_number = uploaded_pull_request_number
      @coverage_check = Logic::ResolveCoverageCheck.call(
        repo_full_name, sha, pull_request_number,
        base_ref: uploaded_branch(:pull_request_base_ref), head_ref: uploaded_branch(:pull_request_head_ref)
      )
      return if @coverage_check

      render json: not_found_error(repo_full_name, sha), status: :not_found
    end

    # The uploader skips quietly on not_installed, e.g. for a fork's own builds
    def not_found_error(repo_full_name, sha)
      if Installation.where("repos @> ?", [{full_name: repo_full_name}].to_json).exists?
        {error: "No coverage check for #{sha} in #{repo_full_name}"}
      else
        {error: "UndercoverCI is not installed on #{repo_full_name}", code: "not_installed"}
      end
    end

    def check_subscription
      return if @coverage_check.repo_public?
      return if @coverage_check.installation.active?

      @error_message = "Your UndercoverCI license has expired, visit https://undercover-ci.com/settings to subscribe."
      render "shared/generic_error", format: :json, status: :unprocessable_content
    end
  end
end
