# frozen_string_literal: true

require "digest"
require_relative "../support/scrubbing_contract"

# CYRB-38 — the Ruby scrubber against the shared scrubbing examples, whose expected output is the
# server's. Examples that apply to Ruby must match; examples reserved to the server must still differ
# exactly as recorded, so a known difference never disappears (or changes) unnoticed.
RSpec.describe "Pinned scrubbing contract" do
  let(:lock) { ScrubbingContract.lock }
  let(:examples) { ScrubbingContract.examples }

  it "keeps every vendored file pinned, with nothing missing and nothing extra" do
    expect(ScrubbingContract.manifest.fetch("components")).to contain_exactly("server", "ruby")
    sums = File.read(File.join(ScrubbingContract::ROOT, "SHA256SUMS"))
    expect(Digest::SHA256.hexdigest(sums)).to eq(lock.fetch("sha256sums"))
    paths = sums.lines.map do |line|
      digest, path = line.chomp.split("  v1/", 2)
      expect(Digest::SHA256.file(File.join(ScrubbingContract::DIR, path)).hexdigest).to eq(digest), path
      path
    end
    expect(paths.sort).to eq(ScrubbingContract.files)
  end

  it "records the published server revision the expected outputs come from" do
    source = lock.fetch("expected_from")
    expect(source).to include("repository" => "bussolabs/closeyourit-rails",
      "path" => "app/services/ingest/pii_scrubbing.rb")
    shared_lock = JSON.parse(File.read(File.join(ScrubbingContract::ROOT, "../LOCK.json")))
    expect(source.fetch("commit")).to eq(shared_lock.fetch("commit"))
    expect(source.fetch("git_blob")).to match(/\A\h{40}\z/)
  end

  it "indexes every fixture exactly once" do
    fixtures = ScrubbingContract.files.select { |path| path.start_with?("fixtures/") }
    expect(examples.map { |example| example.fetch("path") }.sort).to eq(fixtures)
    expect(examples.map { |example| example.fetch("id") }.uniq.size).to eq(examples.size)
  end

  it "declares the components of every example" do
    examples.each do |example|
      expect(ScrubbingContract.declaration_errors(example)).to be_empty, example["id"]
    end
  end

  it "rejects an example that does not declare its components or the reason it is reserved" do
    shared = { "id" => "x", "kind" => "message", "applies_to" => [ "server", "ruby" ] }

    expect(ScrubbingContract.declaration_errors(shared)).to be_empty
    expect(ScrubbingContract.declaration_errors(shared.except("applies_to"))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge("applies_to" => []))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge("applies_to" => [ "python" ]))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge("kind" => "header"))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge("applies_to" => [ "server" ]))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge("applies_to" => [ "server" ],
      "exceptions" => { "ruby" => { "reason" => " ", "observed" => "x" } }))).not_to be_empty
    expect(ScrubbingContract.declaration_errors(shared.merge(
      "exceptions" => { "ruby" => { "reason" => "r", "observed" => "x" } }))).not_to be_empty
  end

  it "compares on the starting configuration, without rules added by the application" do
    configuration = ScrubbingContract.default_scrubber.instance_variable_get(:@configuration)

    expect(configuration.filter_parameters).to be_empty
    expect(configuration.scrub_message_patterns).to be_empty
  end

  it "gives the server's output on every example that applies to Ruby" do
    examples.select { |example| ScrubbingContract.applies?(example) }.each do |example|
      expect(ScrubbingContract.output(example)).to eq(ScrubbingContract.expected(example)), example.fetch("id")
    end
  end

  it "still differs on every example reserved to the server, exactly as recorded" do
    examples.reject { |example| ScrubbingContract.applies?(example) }.each do |example|
      id = example.fetch("id")
      output = ScrubbingContract.output(example)

      expect(output).not_to eq(ScrubbingContract.expected(example)),
        "#{id}: Ruby now gives the server's output — add ruby to applies_to and drop its exception"
      expect(output).to eq(ScrubbingContract.exception(example).fetch("observed")),
        "#{id}: the Ruby output of a known difference changed — review it and update observed"
    end
  end

  it "tries every example of the list, shared or reserved" do
    shared, reserved = examples.partition { |example| ScrubbingContract.applies?(example) }
    tried = (shared + reserved).count { |example| !ScrubbingContract.output(example).nil? }

    expect(tried).to eq(examples.size)
    expect(shared.size).to eq(15)
    expect(reserved).to be_empty
    expect(shared.size + reserved.size).to eq(ScrubbingContract.files.count { |path| path.start_with?("fixtures/") })
    differences = reserved.map { |example| ScrubbingContract.exception(example).fetch("difference") }
    RSpec.configuration.reporter.message(
      "Scrubbing contract: #{shared.size} examples shared with Ruby, " \
      "#{reserved.size} reserved to the server (#{differences.join(", ")})"
    )
  end

  it "rejects a component list that omits the authority" do
    expect(ScrubbingContract.declaration_errors(examples.first.merge("applies_to" => [ "ruby" ]))).not_to be_empty
  end

  it "identifies a regression when a new rule redacts a shared field" do
    expect(ScrubbingContract.divergences).to be_empty
    config = CloseYourIt::Configuration.new
    config.filter_parameters = ScrubbingContract.json("fixtures/fields/benign.json").fetch("input").keys
    expect(ScrubbingContract.divergences(CloseYourIt::Scrubber.new(config))).to include("fields/benign")
  end

  it "compares every expected result with Rails when the checkout is available" do
    rails_root = ENV.fetch("CLOSEYOURIT_RAILS_PATH", File.expand_path("../../../closeyourit-rails", __dir__))
    source = lock.fetch("expected_from")
    path = File.join(rails_root, source.fetch("path"))
    skip "Rails checkout unavailable" unless File.file?(path)

    wrapper = Module.new
    load path, wrapper
    server = Object.new.extend(wrapper::Ingest::PiiScrubbing)
    examples.each do |example|
      input = ScrubbingContract.json(example.fetch("path")).fetch("input")
      output = example.fetch("kind") == "field" ? server.scrub_value(input) : server.scrub_message(input)
      expect(output).to eq(ScrubbingContract.expected(example)), example.fetch("id")
    end
  end
end
