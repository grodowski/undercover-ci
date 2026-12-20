# frozen_string_literal: true

require "rails_helper"

describe "Checks API" do
  let(:user) { User.create!(uid: "1337", email: "foo@bar.com", token: "sekritkey", name: "Foo Bar") }
  let(:headers) { {HTTP_AUTHORIZATION: "Token token=#{user.reset_api_token}"} }
  let(:check) do
    installation = Installation.create!(installation_id: "123123", users: [user])
    CoverageCheck.create!(installation:, head_sha: "b4c0n", state: :complete, repo: {full_name: "user/repo"})
  end

  it "redirects to the latest coverage report" do
    check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"), filename: "#{check.id}_b4c0n.lcov", content_type: "text/plain"
    )

    get "/v1/checks/b4c0n/coverage.json", headers: headers

    expect(response).to have_http_status(:found)
    expect(response.location).to include("#{check.id}_b4c0n.lcov")
  end

  it "redirects to a presigned S3 url in production" do
    check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"), filename: "#{check.id}_b4c0n.lcov", content_type: "text/plain"
    )
    allow(Rails.application.config.active_storage).to receive(:service).and_return(:amazon)
    allow_any_instance_of(ActiveStorage::Blob).to receive(:url).and_return("https://bucket.s3.amazonaws.com/key")

    get "/v1/checks/b4c0n/coverage.json", headers: headers

    expect(response).to redirect_to("https://bucket.s3.amazonaws.com/key")
  end

  it "renders 404 when the report was purged" do
    check

    get "/v1/checks/b4c0n/coverage.json", headers: headers

    expect(response).to have_http_status(:not_found)
    expect(response.parsed_body["error"]).to eq("No coverage report for b4c0n, reports are kept for 30 days")
  end
end
