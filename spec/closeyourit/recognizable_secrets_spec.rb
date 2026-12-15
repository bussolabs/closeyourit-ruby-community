# frozen_string_literal: true

require "digest"
require "json"

RSpec.describe "Recognizable secrets in free text" do
  root = File.expand_path("../../contracts/scrubbing/v1", __dir__)
  lock = JSON.parse(File.read(File.join(root, "../LOCK.json")))
  manifest = JSON.parse(File.read(File.join(root, "secret_scrubbing_manifest.json")))
  file = File.join(root, "secret_scrubbing_cases.json")
  corpus = JSON.parse(File.read(file))
  cases = corpus.fetch("cases")

  subject(:scrubber) { CloseYourIt::Scrubber.new(CloseYourIt::Configuration.new) }

  before(:context) do
    expect(lock.fetch("repository")).to eq(manifest.fetch("source_repository"))
    expect(lock.fetch("commit")).to match(/\A\h{40}\z/)
    expect(lock.fetch("sha256sums")).to eq(Digest::SHA256.file(File.join(root, "SHA256SUMS")).hexdigest)
    expect(lock.slice("contract", "version", "revision")).to eq(manifest.slice("contract", "version", "revision"))
    expect(corpus.fetch("version")).to eq(manifest.fetch("version"))
    expect(Digest::SHA256.file(file).hexdigest).to eq(manifest.fetch("sha256"))
    expect(cases.size).to eq(manifest.fetch("case_count"))
    expect(cases.map { |row| row.fetch("name") }.uniq.size).to eq(cases.size)
  end

  it "uses the split synthetic fixtures from contract v1 revision 2" do
    expect(manifest.values_at("version", "revision")).to eq([ 1, 2 ])
  end

  cases.each do |row|
    it "scrubs #{row.fetch('name')} exactly and idempotently" do
      expected = row.fetch("expected")
      result = scrubber.scrub_message(row.fetch("input").join)
      expect(result).to eq(expected)
      expect(scrubber.scrub_message(result)).to eq(expected)
    end
  end

  it "scans exactly 65536 bytes and drops longer strings in full" do
    limit = "é" * 32_768
    expect(scrubber.scrub_message(limit)).to eq(limit)
    expect(scrubber.scrub_message(limit + "x")).to eq("[FILTERED:scan_limit]")
    expect(scrubber.scrub_message("x" * 65_537)).to eq("[FILTERED:scan_limit]")
  end

  it "preserves a scheme and typed marker in a sensitive header across passes" do
    message = "X-Api-Key: Bearer [FILTERED:jwt]\nOK"
    expect(scrubber.scrub_message(message)).to eq(message)
  end

  it "redacts a suffix attached to a placeholder in an authorization header" do
    expect(scrubber.scrub_message("Authorization: Bearer [FILTERED:jwt]extra")).to eq("Authorization: Bearer [FILTERED]")
  end

  it "never preserves extra data next to a typed placeholder under a sensitive key" do
    expect(scrubber.scrub_message('{"token":"[FILTERED:jwt]extra"}')).to eq('{"token":"[FILTERED]"}')
    expect(scrubber.scrub_message("token=[FILTERED:jwt]extra")).to eq("token=[FILTERED]")
  end
end
