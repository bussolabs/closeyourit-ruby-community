# frozen_string_literal: true

require "digest"

# CYRB-42 — compare backend examples, recording intentional Ruby differences explicitly.
RSpec.describe "Message scrubbing contract v1" do
  SCRUBBING_CONTRACT = File.expand_path("../../contracts/scrubbing/v1", __dir__)

  let(:scrubber) { CloseYourIt::Scrubber.new(CloseYourIt::Configuration.new) }
  let(:cases) { JSON.parse(File.read(File.join(SCRUBBING_CONTRACT, "fixtures/legacy_messages.json"))).fetch("cases") }

  def ruby_expected(item)
    case item.fetch("name")
    when "quoted-number-and-null-stay"
      '{"pin": "[FILTERED]", "secret": "[FILTERED]", "session": "[FILTERED]"}'
    when "assignment-substring-over-redaction"
      item.fetch("input")
    else
      item.fetch("expected")
    end
  end

  keys = JSON.parse(File.read(File.join(SCRUBBING_CONTRACT, "fixtures/keys.json")))
  messages = JSON.parse(File.read(File.join(SCRUBBING_CONTRACT, "fixtures/messages.json")))

  it "pins every shared field and message once" do
    expect(keys.size).to eq(106)
    expect(messages.size).to eq(36)
    expect((keys + messages).map { |item| item.fetch("id") }.uniq.size).to eq(142)
  end

  keys.each do |item|
    it "applies #{item.fetch("id")} to fields, bindings and text" do
      key = item.fetch("key")
      expected = item.fetch("sensitive") ? "[FILTERED]" : "value"
      expect(scrubber.filter_params(key => "value")).to eq(key => expected)
      expect(scrubber.filter_value(key, "value")).to eq(expected)
      expect(scrubber.scrub_message("#{key}=value")).to eq("#{key}=#{expected}")
      expect(scrubber.scrub_message(JSON.generate(key => "value"))).to eq(JSON.generate(key => expected))
    end
  end

  messages.each do |item|
    it "scrubs #{item.fetch("id")} exactly and idempotently" do
      # Keep numeric PINs and other sensitive scalar values out of logs even where Rails preserves them.
      expected = if item.fetch("id") == "quoted-scalars-untouched"
        '{"pin":"[FILTERED]","session":"[FILTERED]","token":"[FILTERED]"}'
      else
        item.fetch("expected")
      end
      actual = scrubber.scrub_message(item.fetch("input"))
      expect(actual).to eq(expected)
      expect(scrubber.scrub_message(actual)).to eq(actual)
    end
  end

  it "matches every checksum and lists every file of the folder" do
    sums = File.read(File.join(SCRUBBING_CONTRACT, "SHA256SUMS"))
    listed = sums.each_line.map do |line|
      expected, relative = line.strip.split("  ./", 2)
      expect(Digest::SHA256.file(File.join(SCRUBBING_CONTRACT, relative)).hexdigest).to eq(expected), relative
      relative
    end

    files = Dir.glob("**/*", base: SCRUBBING_CONTRACT)
               .select { |relative| File.file?(File.join(SCRUBBING_CONTRACT, relative)) } - [ "SHA256SUMS" ]
    expect(listed).to match_array(files)
  end

  it "covers each of the four rules" do
    expect(cases.map { |item| item.fetch("rule") }.uniq)
      .to include("header_in_text", "quoted_value", "inline_assignment", "email_in_text")
  end

  it "returns the expected text on every shared example" do
    cases.each do |item|
      expect(scrubber.scrub_message(item.fetch("input"))).to eq(ruby_expected(item)), item.fetch("name")
    end
  end

  it "is idempotent on every shared example" do
    cases.each do |item|
      expect(scrubber.scrub_message(ruby_expected(item))).to eq(ruby_expected(item)), item.fetch("name")
    end
  end

  # The original fixtures record Rails 934af109. Rails 1dccc3b no longer treats "pan" in
  # "company" or the plural "cards" as sensitive. Ruby keeps filtering the entire cards list.
  def backend_expected(item)
    case item.fetch("name")
    when "assignment-substring-over-redaction", "quoted-list"
      item.fetch("input")
    else
      item.fetch("expected")
    end
  end

  # The module is pure Ruby: it is loaded inside an anonymous module, nothing leaks into the suite.
  describe "against the backend" do
    backend_source = [ ENV["CLOSEYOURIT_RAILS_PATH"], File.expand_path("../../../closeyourit-rails", __dir__) ]
                       .compact.map { |root| File.join(root, "app/services/ingest/pii_scrubbing.rb") }
                       .find { |path| File.file?(path) }

    it "returns the expected text on every shared example", skip: (backend_source ? false : "backend source not found") do
      wrapper = Module.new
      load(backend_source, wrapper)
      backend = Object.new.extend(wrapper::Ingest::PiiScrubbing)

      keys.each do |item|
        expect(wrapper::Ingest::PiiScrubbing.sensitive_name?(item.fetch("key"))).to eq(item.fetch("sensitive"))
      end
      messages.each do |item|
        expect(backend.scrub_message(item.fetch("input"))).to eq(item.fetch("expected")), item.fetch("id")
      end
      cases.each do |item|
        expect(backend.scrub_message(item.fetch("input"))).to eq(backend_expected(item)), item.fetch("name")
      end
    end
  end
end
