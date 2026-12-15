# frozen_string_literal: true

require "time"

module CloseYourIt
  # A single context breadcrumb (query, navigation, custom event) preceding an error.
  # Sentry event shape (`breadcrumbs.values[]`). `data` is already scrubbed upstream (module API).
  class Breadcrumb
    def initialize(message: nil, category: nil, type: "default", level: "info", data: {}, timestamp: nil)
      @timestamp = timestamp || Time.now.utc.iso8601
      @type      = type
      @category  = category
      @level     = level
      @message   = message
      @data      = data
    end

    def to_h
      {
        "timestamp" => @timestamp,
        "type"      => @type,
        "category"  => @category,
        "level"     => @level,
        "message"   => @message,
        "data"      => presence(@data)
      }.reject { |_key, value| value.nil? }
    end

    private

    # Only a non-empty Hash is data: anything else is left out, so the breadcrumb is still built
    # (and its message still reaches the event) instead of raising here, later (CYRB-39).
    def presence(value)
      value.is_a?(Hash) && !value.empty? ? value : nil
    end
  end
end
