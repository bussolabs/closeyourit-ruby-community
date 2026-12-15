# frozen_string_literal: true

require "spec_helper"

RSpec.describe "Wire payload budget (CYRB-45)" do
  let(:limit) { 512 * 1024 }
  let(:config) do
    CloseYourIt::Configuration.new.tap do |c|
      c.endpoint_url = "https://example.invalid"
      c.project_id = "project"
      c.async_threads = 0
    end
  end
  let(:client) { CloseYourIt::Client.new(config) }
  let(:bodies) { [] }

  before do
    stub_request(:post, %r{https://example.invalid/api/v1/projects/project/}).with do |request|
      bodies << request.body
      true
    end.to_return(status: 202)
  end

  after { client.shutdown }

  def event
    CloseYourIt::MessageEvent.new("original", level: "info", configuration: config)
  end

  def log(message, attributes = {})
    CloseYourIt::LogEvent.new(message, level: :info, attributes: attributes, configuration: config)
  end

  def requests
    expect(bodies).not_to be_empty
    expect(bodies.map(&:bytesize)).to all(be <= limit)
    bodies.map { |body| JSON.parse(body) }
  end

  it "measures JSON after before_send and keeps an exact fit untouched" do
    payload = { "message" => "" }
    payload["message"] = "x" * (limit - JSON.generate(payload).bytesize)
    config.before_send = ->(_) { payload }
    client.capture_event(event)
    expect(requests).to eq([ payload ])
    payload["message"] += "é"
    client.capture_event(event)
    expect(requests.last).to include("truncated" => true)
    expect(requests.last["message"]).to start_with("xxx")
    expect(payload).not_to have_key("truncated")
  end

  it "marks a multi-megabyte message already hidden by the privacy scanner" do
    client.capture_event(CloseYourIt::MessageEvent.new("x" * 6_000_000, level: "error", configuration: config))
    expect(requests.first).to include("truncated" => true, "message" => { "formatted" => "[FILTERED:scan_limit]" })
  end

  it "discards only the oldest breadcrumbs needed to keep the exception" do
    CloseYourIt.add_breadcrumb(message: "old", data: { note: "x" * limit })
    CloseYourIt.add_breadcrumb(message: "last")
    client.capture_event(CloseYourIt::ErrorEvent.from_exception(RuntimeError.new("boom"), configuration: config))
    result = requests.first
    expect(result.dig("exception", "values", -1, "value")).to eq("boom")
    expect(result.dig("breadcrumbs", "values").map { |step| step["message"] }).to eq([ "last" ])
    expect(result["truncated"]).to be(true)
    expect(CloseYourIt::Scope.current.to_event_hash.dig("breadcrumbs", "values").length).to eq(2)
  end

  it "retains recent frames, runtime and event identity when optional data exceeds the limit" do
    value = { "type" => "RuntimeError", "value" => "boom",
              "stacktrace" => { "frames" => [ { "file" => "a" * limit }, { "file" => "last" } ] } }
    config.before_send = ->(payload) {
      payload.merge("exception" => { "values" => [ value ] }, "tags" => { "tag" => "a" * limit },
        "request" => { "body" => "b" * limit }, "extra" => { "data" => "c" * limit })
    }
    result = client.capture_event(event)
    expect(requests.first).to eq(result)
    expect(result.dig("exception", "values", 0, "stacktrace", "frames")).to eq([ { "file" => "last" } ])
    expect(result.dig("contexts", "runtime", "name")).to eq("ruby")
    expect(result).to include("truncated" => true, "event_id" => be_a(String))
  end

  it "counts UTF-8 bytes, JSON escapes and array delimiters when splitting logs" do
    entries = [ log("first", text: "é" * 140_000), log("second", text: "\n" * 140_000), log("third") ]
    client.flush_logs(entries)
    expect(requests.map { |batch| batch.map { |entry| entry["message"] } }).to eq([ %w[first], %w[second third] ])
    expect(requests.flatten).to all(include("attributes"))
  end

  it "splits on the comma and brackets, without marking intact entries" do
    entry = { "message" => "" }
    entry["message"] = "x" * (limit / 2 - JSON.generate(entry).bytesize - 1)
    config.before_send = ->(_) { entry }
    client.flush_logs([ log("a"), log("b") ])
    expect(requests).to eq([ [ entry ], [ entry ] ])
  end

  it "fits a single oversized log, including a message expanded by the hook" do
    config.before_send = ->(payload) { payload.merge("message" => "🌍\n" * 120_000) }
    client.flush_logs([ log("test", data: "x" * limit) ])
    item = requests.first.first
    expect(item).to include("truncated" => true, "message" => start_with("🌍\n"))
    expect(item).not_to have_key("attributes")
  end

  it "marks a short usage window that exceeds the server's item count" do
    client.flush_usage(symbols: Array.new(5001) { |i| { kind: "custom", symbol: i.to_s } },
      truncated: false, window_started_at: "2026-01-01", window_ended_at: "2026-01-02")
    expect(requests.first.fetch("symbols").length).to eq(5000)
    expect(requests.first["truncated"]).to be(true)
  end

  it "marks long logs and keeps the main exception when a hook injects oversized data" do
    client.flush_logs([ log("a" * 70_000) ])
    expect(requests.first.first).to include("truncated" => true, "message" => "[FILTERED:scan_limit]")
    config.before_send = ->(payload) { payload.merge("custom" => "x" * limit) }
    client.capture_event(CloseYourIt::ErrorEvent.from_exception(RuntimeError.new("boom"), configuration: config))
    expect(requests.last.dig("exception", "values", -1)).to include("type" => "RuntimeError", "value" => "boom")
    expect(requests.last).to include("truncated" => true, "event_id" => be_a(String))
  end

  it "never transmits bytes added to a queued payload after it was measured" do
    payload, = CloseYourIt::PayloadBudget.measure({ "message" => "ok" })
    payload["message"] = "x" * limit
    transport = CloseYourIt::Transport.new(config)
    expect { transport.send_event(payload, path: event.ingest_path("project")) }
      .to change { CloseYourIt.stats[:failed] }.by(1)
    expect(bodies).to be_empty
  end

  it "preserves essential metric fields and marks a partial usage window" do
    client.capture_event(CloseYourIt::SlowMethodEvent.new("a" * limit, 12, nil, config))
    client.flush_usage(symbols: Array.new(5001) { |i| { kind: "custom", symbol: "a" * 150 + i.to_s } },
      truncated: false, window_started_at: "2026-01-01", window_ended_at: "2026-01-02")
    metric, usage = requests
    expect(metric).to include("kind" => "slow_method", "duration_ms" => 12, "truncated" => true, "label" => start_with("aa"))
    expect(usage["truncated"]).to be(true)
    expect(usage["symbols"].length).to be_between(1, 5000)
  end
end
