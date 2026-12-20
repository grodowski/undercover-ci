# frozen_string_literal: true

require "rails_helper"

describe Logic::RunUndercover do
  include ActiveJob::TestHelper

  let(:coverage_check) do
    user = User.create!(
      uid: "1337",
      email: "foo@bar.com",
      token: "sekritkey",
      name: "Foo Bar"
    )
    installation = Installation.create!(installation_id: "123123", users: [user])
    CoverageCheck.create!(
      installation:,
      head_sha: "b8f95245da7a39788914d388c2fc53781bef0402", # commit sha from fake_repo feature branch
      repo: {"full_name" => "author/repo", "default_branch" => "master"},
      state: :in_progress
    )
  end
  subject { described_class.call(coverage_check) }

  after { FileUtils.rm_rf(@remote_tmp) if @remote_tmp }

  it "logs and returns when CoverageCheck is not in in_progress state" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )
    coverage_check.update!(state: :created)

    allow(Rails.logger).to receive(:info)
    expect(Rails.logger).to receive(:info).once.with(a_string_matching(/\[Logic::RunUndercover\] exiting early/))
    expect(subject).to be_nil
  end

  it "transitions a CoverageCheck from queued to in_progress" do
    coverage_check.update!(state: :queued)
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )

    # simulate a clone error, irrelevant for this test
    stub_get_installation_token
    stub_post_check_runs
    stub_fetch_merge_base
    allow_any_instance_of(described_class).to receive(:remote_url).and_return("file:///nonexistent/repo.git")
    expect_any_instance_of(described_class).to receive(:teardown).once.and_call_original
    expect { subject }.to raise_error(Logic::RunUndercover::CloneError)

    # check that state has been updated
    expect(coverage_check.state).to eq(:in_progress)
  end

  it "raises a RunError if CoverageCheck has zero attached coverage reports" do
    expect { subject }.to raise_error(Logic::RunUndercover::RunError, /coverage_reports can't be blank/)
  end

  it "raises a CloneError when the fetch fails to trigger a retry, without logging the token" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )
    stub_get_installation_token
    stub_post_check_runs
    stub_fetch_merge_base
    allow_any_instance_of(described_class)
      .to receive(:remote_url).and_return("file:///nonexistent/x-access-token:token@github.com/author/repo.git")
    expect_any_instance_of(described_class).to receive(:teardown).once.and_call_original
    allow(Rails.logger).to receive(:info)

    expect { subject }.to raise_error(Logic::RunUndercover::CloneError)
    expect(Rails.logger).to have_received(:info)
      .with(a_string_matching(/clone_repo failed with git fetch: .*\[REDACTED\]/))
    expect(Rails.logger).not_to have_received(:info).with(a_string_including(":token@"))
  end

  it "raises a CheckoutError when git checkout fails to trigger a retry" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )
    stub_get_installation_token
    stub_post_check_runs
    stub_fetch_merge_base
    use_fake_remote
    allow(Open3).to receive(:capture3).and_call_original
    allow(Open3).to receive(:capture3).with(anything, "git", "-C", anything, "checkout", any_args)
                                      .and_return([
                                                    "",
                                                    "error: boom",
                                                    instance_double(Process::Status, success?: false)
                                                  ])
    expect_any_instance_of(described_class).to receive(:teardown).once.and_call_original

    expect { subject }.to raise_error(Logic::RunUndercover::CheckoutError)
  end

  it "logs when GitHub API fails to fetch the merge base" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )
    stub_get_installation_token
    stub_post_check_runs
    stub_fetch_merge_base_error
    allow(Rails.logger).to receive(:info)
    expect(Rails.logger).to receive(:info)
      .once
      .with(a_string_matching(/\[Logic::RunUndercover\] update_compare_to_merge_base failed/))
    expect_any_instance_of(described_class).to receive(:teardown).once.and_call_original

    expect { subject }.to raise_error(Octokit::ServiceUnavailable)
  end

  context "with a check started by a fork pull request upload" do
    before do
      coverage_check.update!(pull_request_number: 42)
      coverage_check.coverage_reports.attach(
        io: File.open("spec/fixtures/coverage.lcov"),
        filename: "#{coverage_check.id}_b4c0n.lcov",
        content_type: "text/plain"
      )
      stub_get_installation_token
      stub_post_check_runs
      stub_fetch_merge_base
      allow(Open3).to receive(:capture3).and_call_original
    end

    it "analyses a head commit that is only reachable through the pull request ref" do
      use_fake_remote(fork_pull_request: 42)

      subject

      expect(Open3).to have_received(:capture3)
        .with(anything, "git", "-C", anything, "fetch", any_args, "+refs/pull/42/head:refs/remotes/origin/pull/42")
      expect(Open3).not_to have_received(:capture3)
        .with(anything, "git", "-C", anything, "fetch", any_args, coverage_check.head_sha)
      coverage_check.reload
      expect(coverage_check.state).to eq(:complete)
      expect(coverage_check.nodes.where(flagged: true).pluck(:node_name)).to eq(["untested"])
    end

    it "compares against the merge base with the pull request's target branch" do
      coverage_check.update!(base_sha: "develop")
      compare_stub = WebMock
                     .stub_request(:get, "https://api.github.com/repos/author/repo/compare/develop...#{coverage_check.head_sha}")
                     .to_return(
                       status: 200,
                       body: {merge_base_commit: {sha: "953a8049abaaa57f8db4ff97a55114283355d17e"}}.to_json,
                       headers: {"Content-Type" => "application/json"}
                     )
      use_fake_remote(fork_pull_request: 42)

      subject

      expect(compare_stub).to have_been_requested
      expect(Open3).to have_received(:capture3)
        .with(anything, "git", "-C", anything, "fetch", any_args, "953a8049abaaa57f8db4ff97a55114283355d17e", anything)
      expect(coverage_check.reload.state).to eq(:complete)
    end

    it "escapes a target branch with characters outside a URL path" do
      coverage_check.update!(base_sha: "rélease/1+x")
      compare_stub = WebMock
                     .stub_request(:get, "https://api.github.com/repos/author/repo/compare/r%C3%A9lease/1%2Bx...#{coverage_check.head_sha}")
                     .to_return(
                       status: 200,
                       body: {merge_base_commit: {sha: "953a8049abaaa57f8db4ff97a55114283355d17e"}}.to_json,
                       headers: {"Content-Type" => "application/json"}
                     )
      use_fake_remote(fork_pull_request: 42)

      subject

      expect(compare_stub).to have_been_requested
    end

    it "fetches the head sha directly when the pull request ref has moved on" do
      remote = use_fake_remote(fork_pull_request: 42)
      system(
        "git", "--git-dir", remote, "update-ref", "refs/pull/42/head",
        "dce6e1e942a782506dd37eda819dead236c112da", exception: true
      )

      subject

      expect(Open3).to have_received(:capture3)
        .with(anything, "git", "-C", anything, "fetch", any_args, coverage_check.head_sha)
      expect(coverage_check.reload.state).to eq(:complete)
    end
  end

  # The apt buildpack's git on Heroku-24+ looks for templates in /usr/share/git-core, which isn't there
  it "writes the sparse checkout patterns when git init finds no templates" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )

    stub_get_installation_token
    stub_fetch_merge_base
    stub_post_check_runs

    use_fake_remote
    repo_path = "tmp/job/#{coverage_check.id}"
    allow_any_instance_of(described_class).to receive(:run_undercover_cmd).and_wrap_original do |method, *args|
      @sparse_patterns = File.read(File.join(repo_path, ".git/info/sparse-checkout"))
      method.call(*args)
    end

    Dir.mktmpdir do |empty_templates|
      original = ENV.fetch("GIT_TEMPLATE_DIR", nil)
      ENV["GIT_TEMPLATE_DIR"] = empty_templates
      subject
    ensure
      ENV["GIT_TEMPLATE_DIR"] = original
    end

    expect(@sparse_patterns).to eq("/.undercover\n/foo.rb\n")
    expect(coverage_check.reload.state).to eq(:complete)
  end

  it "clones the repository and runs the undercover command" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )

    stub_get_installation_token
    stub_fetch_merge_base
    check_runs_stub = stub_post_check_runs

    use_fake_remote
    repo_path = "tmp/job/#{coverage_check.id}"
    allow_any_instance_of(described_class).to receive(:run_undercover_cmd).and_wrap_original do |method, *args|
      @sparse_patterns = File.read(File.join(repo_path, ".git/info/sparse-checkout"))
      @promisor = `git -C #{repo_path} config remote.origin.promisor`.strip
      @symlinks = `git -C #{repo_path} config core.symlinks`.strip
      method.call(*args)
    end

    subject

    expect(@sparse_patterns).to eq("/.undercover\n/foo.rb\n")
    expect(@promisor).to eq("true")
    expect(@symlinks).to eq("false")

    coverage_check.reload
    expect(coverage_check.state).to eq(:complete)
    expect(coverage_check.result).to eq(:failed)
    expect(coverage_check.nodes.map(&:attributes).map(&:symbolize_keys)).to contain_exactly(
      hash_including(
        path: "foo.rb",
        node_type: "module",
        node_name: "Foo",
        start_line: 1,
        end_line: 11,
        coverage: 0.8333,
        flagged: false
      ),
      hash_including(
        path: "foo.rb",
        node_type: "instance method",
        node_name: "tested",
        start_line: 7,
        end_line: 10,
        coverage: 1.0,
        flagged: false
      ),
      hash_including(
        path: "foo.rb",
        node_type: "instance method",
        node_name: "untested",
        start_line: 2,
        end_line: 5,
        coverage: 0.5,
        flagged: true
      )
    )

    expect(check_runs_stub).to have_been_requested.twice
  end

  it "handles JSON coverage reports" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.json"),
      filename: "#{coverage_check.id}_b4c0n.json",
      content_type: "application/json"
    )

    stub_get_installation_token
    stub_fetch_merge_base
    check_runs_stub = stub_post_check_runs

    use_fake_remote

    subject

    coverage_check.reload
    expect(coverage_check.state).to eq(:complete)
    expect(check_runs_stub).to have_been_requested.twice
  end

  it "does not complete the coverage check when the GitHub post fails" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )

    stub_get_installation_token
    stub_fetch_merge_base
    stub_post_check_runs

    use_fake_remote

    allow_any_instance_of(CheckRuns::Complete).to receive(:post).and_return(false)

    subject

    coverage_check.reload
    expect(coverage_check.state).not_to eq(:complete)
  end

  it "cancels the check when undercover can't resolve the compare ref and returns a helpful error message" do
    allow_any_instance_of(Undercover::Changeset).to receive(:file_paths)
      .and_raise(Undercover::Changeset::GitError, "compare ref `main` was not found in the local repository")

    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )

    stub_get_installation_token
    check_runs_stub = stub_post_check_runs
    stub_fetch_merge_base
    expect_any_instance_of(described_class).to receive(:clone_repo).once
    expect_any_instance_of(described_class).to receive(:checkout).once
    expect_any_instance_of(described_class).to receive(:teardown).once.and_call_original

    perform_enqueued_jobs { subject }

    expect(coverage_check.reload.state).to eq(:canceled)
    expect(check_runs_stub).to have_been_requested.twice

    expect(WebMock).to have_requested(:post, "https://api.github.com/repos/author/repo/check-runs")
      .with(body: /compare ref `main` was not found/).times(1)
  end

  # A copy of spec/fixtures/fake_repo standing in for GitHub, with partial clone enabled so
  # file contents really are left out of the fetch and downloaded on demand.
  # With fork_pull_request, the feature branch exists only as that pull request's ref.
  def use_fake_remote(fork_pull_request: nil)
    @remote_tmp = Dir.mktmpdir
    remote = File.join(@remote_tmp, "remote.git")
    FileUtils.cp_r("spec/fixtures/fake_repo/fake.git", remote)
    %w[uploadpack.allowFilter uploadpack.allowAnySHA1InWant].each do |key|
      system("git", "--git-dir", remote, "config", key, "true", exception: true)
    end
    if fork_pull_request
      system(
        "git", "--git-dir", remote, "update-ref", "refs/pull/#{fork_pull_request}/head", "feature",
        exception: true
      )
      system("git", "--git-dir", remote, "update-ref", "-d", "refs/heads/feature", exception: true)
    end
    allow_any_instance_of(described_class).to receive(:remote_url).and_return("file://#{remote}")
    remote
  end

  def stub_get_installation_token
    WebMock
      .stub_request(:post, "https://api.github.com/app/installations/123123/access_tokens")
      .to_return(
        status: 200,
        body: {token: "token"}.to_json,
        headers: {"Content-Type" => "application/json"}
      )
  end

  def stub_post_check_runs
    WebMock
      .stub_request(:post, "https://api.github.com/repos/author/repo/check-runs")
      .to_return(status: 200, body: "", headers: {"Content-Type" => "application/json"})
  end

  def stub_fetch_merge_base
    compare_json = {
      # actual commits from spec/fixtures/fake_repo
      base_commit: {sha: "dce6e1e942a782506dd37eda819dead236c112da"},
      merge_base_commit: {sha: "953a8049abaaa57f8db4ff97a55114283355d17e"}
    }.to_json

    WebMock
      .stub_request(:get, /https:\/\/api.github.com\/repos\/author\/repo\/compare\/\w+\.\.\.\w+/)
      .to_return(status: 200, body: compare_json, headers: {"Content-Type" => "application/json"})
  end

  def stub_fetch_merge_base_error
    WebMock
      .stub_request(:get, /https:\/\/api.github.com\/repos\/author\/repo\/compare\/\w+\.\.\.\w+/)
      .to_return(status: 503)
  end

  it "authenticates the remote with the installation token" do
    coverage_check.coverage_reports.attach(
      io: File.open("spec/fixtures/coverage.lcov"),
      filename: "#{coverage_check.id}_b4c0n.lcov",
      content_type: "text/plain"
    )
    runner = described_class.new(coverage_check)
    runner.instance_variable_set(:@token, "t0k3n")

    expect(runner.__send__(:remote_url)).to eq("https://x-access-token:t0k3n@github.com/author/repo.git")
  end

  describe "#build_undercover_options" do
    let(:runner) { described_class.new(coverage_check) }
    let(:repo_path) { "tmp/job/#{coverage_check.id}" }

    before do
      coverage_check.coverage_reports.attach(
        io: File.open("spec/fixtures/coverage.lcov"),
        filename: "#{coverage_check.id}_b4c0n.lcov",
        content_type: "text/plain"
      )
      FileUtils.mkdir_p(repo_path)
    end

    after do
      FileUtils.rm_rf(repo_path)
    end

    it "builds options without .undercover file" do
      opts = runner.__send__(:build_undercover_options)

      expect(opts.lcov).to eq(runner.instance_variable_get(:@coverage_tmpfile).path)
      expect(opts.compare).to eq(runner.instance_variable_get(:@run).compare)
      expect(opts.max_warnings_limit).to eq(500)
    end

    it "respects .undercover file when present" do
      config_content = <<~CONFIG
        -r ruby24
        -w 25
        -f *.rb,*.rake
        -x test/*,spec/*
      CONFIG
      File.write(File.join(repo_path, ".undercover"), config_content)

      opts = nil
      expect { opts = runner.__send__(:build_undercover_options) }.to output(/--ruby-syntax is ignored/).to_stderr

      expect(opts.max_warnings_limit).to eq(500) # CI override
      expect(opts.glob_allow_filters).to eq(["*.rb", "*.rake"])
      expect(opts.glob_reject_filters).to eq(["test/*", "spec/*"])
    end

    it "overrides CI-controlled options from .undercover file" do
      config_content = <<~CONFIG
        -c origin/main
        -l different.lcov
        -s different.json
        -p /some/path
        -g /some/git/dir
        -r ruby25
        -w 10
      CONFIG
      File.write(File.join(repo_path, ".undercover"), config_content)

      opts = runner.__send__(:build_undercover_options)

      expect(opts.compare).to eq(runner.instance_variable_get(:@run).compare)
      expect(opts.lcov).to eq(runner.instance_variable_get(:@coverage_tmpfile).path)
      expect(opts.max_warnings_limit).to eq(500)
    end

    it "handles .undercover file with only CI-controlled options" do
      config_content = <<~CONFIG
        -c origin/main
        -l different.lcov
        -p /some/path
      CONFIG
      File.write(File.join(repo_path, ".undercover"), config_content)

      opts = runner.__send__(:build_undercover_options)

      expect(opts.compare).to eq(runner.instance_variable_get(:@run).compare)
      expect(opts.lcov).to eq(runner.instance_variable_get(:@coverage_tmpfile).path)
    end

    it "handles JSON coverage format" do
      coverage_check.coverage_reports.first.destroy
      coverage_check.coverage_reports.attach(
        io: File.open("spec/fixtures/coverage.json"),
        filename: "#{coverage_check.id}_b4c0n.json",
        content_type: "application/json"
      )

      runner_json = described_class.new(coverage_check)
      FileUtils.mkdir_p("tmp/job/#{coverage_check.id}")

      opts = runner_json.__send__(:build_undercover_options)

      expect(opts.simplecov_resultset).to eq(runner_json.instance_variable_get(:@coverage_tmpfile).path)
      expect(opts.lcov).to be_nil

      FileUtils.rm_rf("tmp/job/#{coverage_check.id}")
    end
  end
end
