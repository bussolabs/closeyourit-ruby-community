# frozen_string_literal: true

require "json"

module CloseYourIt
  # The limit applies to the actual UTF-8 JSON, including escaping, commas and brackets.
  # Keep the JS SDK's margin below both gateway and ingest limits (CYRB-45).
  class PayloadBudget
    MAX_BYTES = 512 * 1024
    CORE_CONTEXTS = %w[runtime os app device replay].freeze
    CORE_FIELDS = %w[event_id timestamp level platform trace_id environment release
                     sample_id kind subtype label sql duration_ms occurred_at
                     window_started_at window_ended_at truncated].freeze

    def self.measure(payload, limit: MAX_BYTES)
      encoded = JSON.generate(payload)
      return [ payload, encoded.bytesize ] if encoded.bytesize <= limit

      # Copy only oversized data. Never modify application objects returned by before_send.
      reduced = new(JSON.parse(encoded), limit).reduce
      [ reduced, JSON.generate(reduced).bytesize ]
    end

    def self.each_batch(entries, max_count)
      batch = []
      bytes = 2 # []
      entries.each do |payload, size|
        if !batch.empty? && (batch.size == max_count || bytes + 1 + size > MAX_BYTES)
          yield batch
          batch = []
          bytes = 2
        end
        bytes += size + (batch.empty? ? 0 : 1)
        batch << payload
      end
      yield batch unless batch.empty?
    end

    def initialize(payload, limit)
      @data = payload
      @limit = limit
    end

    def reduce
      @data["truncated"] = true
      trim_oldest(@data["symbols"])
      if @data["breadcrumbs"].is_a?(Hash)
        steps = @data["breadcrumbs"]["values"]
        trim_oldest(steps)
        @data.delete("breadcrumbs") if steps == []
      end
      return @data if fits?

      @data.delete("request")
      return @data if fits?

      contexts = @data["contexts"]
      contexts.keep_if { |key, _| CORE_CONTEXTS.include?(key) } if contexts.is_a?(Hash)
      return @data if fits?

      %w[extra tags attributes bindings arguments].each do |key|
        return @data if @data.delete(key) && fits?
      end

      exceptions.each do |exception|
        stack = exception["stacktrace"]
        trim_oldest(stack["frames"]) if stack.is_a?(Hash)
        return @data if fits?
      end
      essential_fields
    end

    private

    def fits?
      JSON.generate(@data).bytesize <= @limit
    end

    def exceptions
      values = @data["exception"]["values"] if @data["exception"].is_a?(Hash)
      values.is_a?(Array) ? values.grep(Hash) : []
    end

    # Drop a prefix in a single pass rather than re-encoding a long history after each removal.
    def trim_oldest(items)
      return unless items.is_a?(Array)

      excess = JSON.generate(@data).bytesize - @limit
      count = 0
      while excess.positive? && count < items.length
        excess -= JSON.generate(items[count]).bytesize + (count + 1 < items.length ? 1 : 0)
        count += 1
      end
      items.shift(count)
    end

    # An arbitrary hook can inflate any field. Bound the number and size of retained values
    # even with JSON control characters (up to six bytes per byte), keeping the main error last.
    def essential_fields
      result = @data.slice(*CORE_FIELDS).transform_values { |value| scalar(value) }.compact
      message = @data["message"]
      if message.is_a?(Hash)
        result["message"] = { "formatted" => scalar(message["formatted"]) }
      elsif message
        result["message"] = scalar(message)
      end
      if (error = exceptions.last)
        main = error.slice("type", "value").transform_values { |value| scalar(value) }
        result["exception"] = { "values" => [ main ] }
      end
      result["symbols"] = [] if @data.key?("symbols")
      result
    end

    def scalar(value)
      case value
      when String then value.byteslice(0, 4096).scrub("")
      when Numeric then value if value.to_s.bytesize <= 64
      when true, false then value
      end
    end
  end
end
