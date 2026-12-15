# frozen_string_literal: true

require "json"

# Shared scrubbing examples (CYRB-38): the pinned copy in contracts/scrubbing/components/v1 and the comparison
# of the Ruby scrubber against it.
module ScrubbingContract
  ROOT = File.expand_path("../../contracts/scrubbing/components", __dir__)
  DIR = File.join(ROOT, "v1")
  COMPONENT = "ruby"
  KINDS = %w[field message].freeze

  def self.json(relative) = JSON.parse(File.read(File.join(DIR, relative)))
  def self.lock = JSON.parse(File.read(File.join(ROOT, "LOCK.json")))
  def self.manifest = json("manifest.json")
  def self.examples = manifest.fetch("examples")

  # Every file of the pinned copy, relative to v1.
  def self.files
    Dir.glob("**/*", File::FNM_DOTMATCH, base: DIR).select { |path| File.file?(File.join(DIR, path)) }.sort
  end

  def self.applies?(example) = example.fetch("applies_to").include?(COMPONENT)
  def self.expected(example) = json(example.fetch("path")).fetch("expected")
  def self.exception(example) = example.fetch("exceptions").fetch(COMPONENT)

  # What makes one manifest entry unusable; empty when the entry is well declared.
  def self.declaration_errors(example, components = manifest.fetch("components"))
    applies_to = example["applies_to"]
    unless applies_to.is_a?(Array) && applies_to.any? && applies_to.all? { |name| components.include?(name) } &&
           applies_to.uniq.size == applies_to.size
      return [ "applies_to must list the components the example applies to (known: #{components.join(", ")})" ]
    end

    errors = []
    errors << "expected outputs require the server component" unless applies_to.include?("server")
    errors << "kind must be one of #{KINDS.join(", ")}" unless KINDS.include?(example["kind"])
    exception = example.dig("exceptions", COMPONENT)
    if applies_to.include?(COMPONENT)
      errors << "an example that applies to #{COMPONENT} cannot carry a #{COMPONENT} exception" if exception
    elsif !exception.is_a?(Hash) || exception["reason"].to_s.strip.empty? ||
          exception["difference"].to_s.strip.empty? || !exception.key?("observed")
      errors << "an example reserved from #{COMPONENT} needs exceptions.#{COMPONENT} with difference, reason and observed"
    end
    errors
  end

  # Always the starting configuration: rules added by an application would change the result.
  def self.default_scrubber = CloseYourIt::Scrubber.new(CloseYourIt::Configuration.new)

  def self.output(example, scrubber = default_scrubber)
    input = json(example.fetch("path")).fetch("input")
    example.fetch("kind") == "field" ? scrubber.filter_params(input) : scrubber.scrub_message(input)
  end

  # Ids of the examples that apply to Ruby whose output is not the expected one.
  def self.divergences(scrubber = default_scrubber)
    examples.select { |example| applies?(example) }
            .reject { |example| output(example, scrubber) == expected(example) }
            .map { |example| example.fetch("id") }
  end
end
