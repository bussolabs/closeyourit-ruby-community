# frozen_string_literal: true

require "timeout"

# A controlled clock for the attempt cap (CYRB-41): tests never wait on the real one. `within` stands
# in for Timeout.timeout and arms a virtual deadline; the fake network calls `advance` as it transmits.
# Reaching the deadline stops time there and raises Timeout::Error where the network is, exactly what
# the real Timeout does to the interrupted thread.
class VirtualClock
  attr_reader :now, :clocks

  def initialize
    @now = 0.0
    @deadline = nil
    @clocks = []
  end

  def within(seconds)
    @clocks << seconds
    @deadline = @now + seconds
    yield
  ensure
    @deadline = nil
  end

  def advance(seconds)
    @now += seconds
    return unless @deadline && @now >= @deadline

    @now = @deadline
    raise Timeout::Error, "execution expired"
  end
end
