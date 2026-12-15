# frozen_string_literal: true

require "spec_helper"

# CYRB-39 — the public API never raises into the app, whatever it is handed: empty, wrong-typed,
# binary or self-containing data. Empty data is ignored silently, wrong data is dropped with a
# line on the internal logger, and a block written by the app keeps raising its own errors.
# Sits next to defensive_branches_spec.rb, which covers the "no-op when disabled" half of the promise.
RSpec.describe "public API with hostile input (CYRB-39)" do
  let(:events_url) { "https://closeyour.it/api/v1/projects/00000000-0000-4000-8000-000000000000/events" }
  let(:logs_url) { "https://closeyour.it/api/v1/projects/00000000-0000-4000-8000-000000000000/logs" }
  let(:internal_logger) { instance_spy(Logger) }
  let(:send_pii) { false }

  let(:cyclic_hash) { { "name" => "loop" }.tap { |h| h["self"] = h } }
  let(:cyclic_array) { [ "loop" ].tap { |a| a << a } }
  let(:binary) { "caf\xC3\xA9 \xFF\xFE".b }
  # Thousands of nested containers closed in a ring: the repetition is too deep to be reached
  # before the stack runs out, so only the depth limit stops the walk.
  let(:deep_ring) do
    ring = []
    ring_end = 10_000.times.reduce(ring) { |container, _| [].tap { |inner| container << inner } }
    ring_end << ring
    ring
  end
  let(:deep_hash) { 10_000.times.reduce({}) { |inner, _| { "k" => inner } } }

  # Every kind of hostile value the app can hand over by mistake.
  let(:hostile_values) do
    [ nil, {}, [], "", 42, 4.2, :sym, "text", binary, [ 1, 2 ], Object.new, BasicObject.new,
      cyclic_hash, cyclic_array, deep_ring, deep_hash, { "ring" => deep_ring }, "frozen".freeze,
      RuntimeError.new("frozen").freeze, StandardError.new.freeze ]
  end

  around do |example|
    previous = CloseYourIt.instance_variable_get(:@internal_logger)
    example.run
  ensure
    CloseYourIt.internal_logger = previous
  end

  before do
    initialize_client
    CloseYourIt.internal_logger = internal_logger
    stub_request(:post, events_url).to_return(status: 202)
    stub_request(:post, logs_url).to_return(status: 202)
  end

  def initialize_client
    pii = send_pii
    CloseYourIt.init do |c|
      c.endpoint_url = "https://closeyour.it"
      c.token = "tok"
      c.project_id = "00000000-0000-4000-8000-000000000000"
      c.async_threads = 0
      c.send_pii = pii
      c.logs_enabled = true
    end
  end

  after { CloseYourIt.shutdown }

  def sent_events
    bodies = []
    expect(WebMock).to have_requested(:post, events_url).with { |req| bodies << JSON.parse(req.body) }.at_least_once
    bodies
  end

  def scope_hash
    CloseYourIt::Scope.current.to_event_hash
  end

  describe "user, tags and context" do
    it "keeps an existing user and still sends after an empty user update" do
      CloseYourIt.set_user(id: 7)
      CloseYourIt.set_user(nil)
      CloseYourIt.capture_exception(RuntimeError.new("anonymous request"))
      expect(sent_events.last["user"]).to eq("id" => 7)
    end

    it "ignores empty data silently: nothing saved, nothing logged (scenarios 1 and 3)" do
      [ nil, {} ].each do |empty|
        expect { CloseYourIt.set_user(empty) }.not_to raise_error
        expect { CloseYourIt.set_tags(empty) }.not_to raise_error
        expect { CloseYourIt.set_context("checkout", empty) }.not_to raise_error
      end

      expect(scope_hash).to eq({})
      expect(internal_logger).not_to have_received(:warn)
      expect(internal_logger).not_to have_received(:error)
    end

    it "drops data of another type with a warning on the internal logger (scenario 2)" do
      [ 42, "user-42", [ 1, 2 ], Object.new ].each do |wrong|
        expect(CloseYourIt.set_user(wrong)).to be_nil
        expect(CloseYourIt.set_tags(wrong)).to be_nil
        expect(CloseYourIt.set_context("checkout", wrong)).to be_nil
      end

      expect(scope_hash).to eq({})
      expect(internal_logger).to have_received(:warn).with(/set_user: expected a Hash, got Integer/)
      expect(internal_logger).to have_received(:warn).with(/set_tags: expected a Hash, got String/)
      expect(internal_logger).to have_received(:warn).with(/set_context: expected a Hash, got Array/)
    end

    it "accepts a Hash-like object answering to_hash" do
      params = Struct.new(:pairs) { def to_hash = pairs }.new({ id: 7 })
      CloseYourIt.set_user(params)

      expect(scope_hash["user"]).to eq("id" => 7)
    end

    it "keeps sending the id of a logged-in user (scenario 7)" do
      CloseYourIt.set_user(id: 42)
      CloseYourIt.capture_exception(RuntimeError.new("boom"))

      expect(sent_events.last["user"]).to eq("id" => 42)
    end
  end

  describe "breadcrumbs" do
    it "records a step with invalid data without its data, keeping the message (scenario 4)" do
      CloseYourIt.add_breadcrumb(message: "checkout started", data: 42)
      CloseYourIt.add_breadcrumb(message: "no data", data: nil)
      CloseYourIt.capture_exception(RuntimeError.new("boom"))

      crumbs = sent_events.last.dig("breadcrumbs", "values")
      expect(crumbs.map { |c| c["message"] }).to eq([ "checkout started", "no data" ])
      expect(crumbs).to all(satisfy { |c| !c.key?("data") })
      expect(internal_logger).to have_received(:warn).with(/add_breadcrumb: data must be a Hash, got Integer/)
    end

    it "builds the event even when a breadcrumb carries a non-Hash data set by hand" do
      CloseYourIt::Scope.current.add_breadcrumb(CloseYourIt::Breadcrumb.new(message: "raw", data: "text"))

      expect(scope_hash.dig("breadcrumbs", "values", 0)).not_to have_key("data")
    end
  end

  describe "data that contains itself (scenario 5)" do
    it "preserves exactly 32 containers and truncates only the next container" do
      scrubber = CloseYourIt::Scrubber.new(CloseYourIt.configuration)
      boundary = 32.times.reduce("leaf") { |inner, _| { "k" => inner } }
      expect(scrubber.filter_params(boundary)).to eq(boundary)
      expect(scrubber.sanitize(boundary)).to eq(boundary)
      expect(scrubber.filter_log_attributes(boundary)).to eq(boundary)
      deeper = { "k" => boundary }
      expect(scrubber.filter_params(deeper).dig(*Array.new(32, "k"))).to eq("[TRUNCATED]")
    end

    it "normalizes nested log keys and redacts in the same traversal" do
      scrubber = CloseYourIt::Scrubber.new(CloseYourIt.configuration)
      input = { data: [ { password: "secret", count: 2 } ] }
      expect(scrubber.filter_log_attributes(input))
        .to eq("data" => [ { "password" => "[FILTERED]", "count" => 2 } ])
      expect(input[:data].first[:password]).to eq("secret")
    end

    it "replaces the repetition with a placeholder and still sends the error" do
      CloseYourIt.set_context("loop", cyclic_hash)
      CloseYourIt.set_extra("list", cyclic_array)
      CloseYourIt.add_breadcrumb(message: "loop", data: cyclic_hash)

      expect { CloseYourIt.capture_exception(RuntimeError.new("boom")) }.not_to raise_error

      event = sent_events.last
      # set_context stores a copy with string keys, which points to the original: the cycle is cut
      # one level down, where the original repeats.
      expect(event.dig("contexts", "loop"))
        .to eq("name" => "loop", "self" => { "name" => "loop", "self" => "[Circular]" })
      expect(event.dig("extra", "list")).to eq([ "loop", "[Circular]" ])
      expect(event.dig("breadcrumbs", "values", 0, "data")).to eq("name" => "loop", "self" => "[Circular]")
    end

    context "with send_pii" do
      let(:send_pii) { true }

      it "sends a self-containing user with the placeholder" do
        CloseYourIt.set_user("id" => 1, "profile" => cyclic_hash)
        CloseYourIt.capture_exception(RuntimeError.new("boom"))

        expect(sent_events.last["user"]).to eq("id" => 1, "profile" => { "name" => "loop", "self" => "[Circular]" })
      end
    end

    it "sends a log whose attributes contain themselves" do
      CloseYourIt.log(:error, "loop", payload: cyclic_hash)
      CloseYourIt.flush_logs

      expect(WebMock).to have_requested(:post, logs_url).with { |req|
        JSON.parse(req.body).first.dig("attributes", "payload") == { "name" => "loop", "self" => "[Circular]" }
      }
    end

    it "cuts a deep ring at the depth limit and still sends the error, logging nothing" do
      CloseYourIt.add_breadcrumb(message: "ring", data: { "ring" => deep_ring })
      CloseYourIt.set_context("ring", { "ring" => deep_ring })
      CloseYourIt.set_extra("chain", deep_hash)

      expect { CloseYourIt.capture_exception(RuntimeError.new("boom")) }.not_to raise_error

      event = sent_events.last
      depth = ->(value) { value.is_a?(Array) ? 1 + depth.call(value.first) : 0 }
      crumb_ring = event.dig("breadcrumbs", "values", 0, "data", "ring")
      expect(depth.call(crumb_ring)).to eq(CloseYourIt::Scrubber::MAX_DEPTH - 1)
      expect(crumb_ring.flatten).to eq([ "[TRUNCATED]" ])
      expect(event.dig("contexts", "ring", "ring").flatten).to eq([ "[TRUNCATED]" ])
      expect(event.dig("extra", "chain").to_s).to include("[TRUNCATED]")
      expect(internal_logger).not_to have_received(:error)
    end

    it "cuts a deep ring in log attributes too" do
      CloseYourIt.log(:error, "ring", payload: deep_ring)
      CloseYourIt.flush_logs

      expect(WebMock).to have_requested(:post, logs_url).with { |req|
        JSON.parse(req.body).first.dig("attributes", "payload").flatten == [ "[TRUNCATED]" ]
      }
    end

    it "copies an object reached twice through different branches: that is not a cycle" do
      shared = { "v" => 1 }
      scrubber = CloseYourIt::Scrubber.new(CloseYourIt.configuration)

      expect(scrubber.filter_params("a" => shared, "b" => [ shared, shared ]))
        .to eq("a" => { "v" => 1 }, "b" => [ { "v" => 1 }, { "v" => 1 } ])
    end
  end

  describe "frozen exceptions" do
    it "are still sent without mutating the exception" do
      expect { CloseYourIt.capture_exception(RuntimeError.new("frozen").freeze) }.not_to raise_error

      expect(sent_events.last.dig("exception", "values", -1, "value")).to eq("frozen")
      expect(internal_logger).not_to have_received(:error)
    end
  end

  describe "binary text" do
    it "reaches the ingest as valid UTF-8 in user, tags, extra and message" do
      CloseYourIt.set_user("id" => binary)
      CloseYourIt.set_tag(binary, binary)
      CloseYourIt.set_extra("raw", binary)
      CloseYourIt.capture_message(binary)

      event = sent_events.last
      expect(event["user"]["id"]).to start_with("café")
      expect(event["tags"].values.first).to start_with("café")
      expect(event["message"]["formatted"]).to start_with("café")
    end
  end

  # DOD-7 — every public function, every hostile value: none raises into the app.
  describe "every public function with every hostile value" do
    it "accepts omitted arguments at every entry point" do
      CloseYourIt.singleton_methods(false).each do |name|
        next if name == :internal_logger= # Ruby assignment always supplies its value.

        expect { CloseYourIt.public_send(name) }.not_to raise_error, "#{name} raised with omitted arguments"
      end
      CloseYourIt::LogDevice.public_instance_methods(false).each do |name|
        expect { CloseYourIt.logger.public_send(name) }.not_to raise_error
      end
    end

    it "never raises" do
      hostile_values.each_with_index do |value, index|
        calls = {
          init: -> { initialize_client },
          configuration: -> { CloseYourIt.configuration },
          configured?: -> { CloseYourIt.configured? },
          enabled?: -> { CloseYourIt.enabled? },
          internal_logger: -> { CloseYourIt.internal_logger },
          :internal_logger= => -> {
            CloseYourIt.internal_logger = value
            CloseYourIt.internal_log(:warn, "diagnostic")
            CloseYourIt.internal_logger = internal_logger
          },
          internal_log: -> { CloseYourIt.internal_log(:warn, value) },
          in_internal_log?: -> { CloseYourIt.in_internal_log? },
          logs_active?: -> { CloseYourIt.logs_active? },
          ignored_log_message?: -> { CloseYourIt.ignored_log_message?(value) },
          notify_diagnostic: -> { CloseYourIt.notify_diagnostic(value, detail: value) },
          stats: -> { CloseYourIt.stats },
          usage_registry: -> { CloseYourIt.usage_registry },
          shutdown: -> { CloseYourIt.shutdown; initialize_client },
          after_fork: -> { CloseYourIt.shutdown; CloseYourIt.after_fork; initialize_client },
          clear_scope: -> { CloseYourIt.clear_scope },
          set_user: -> { CloseYourIt.set_user(value) },
          set_tag: -> { CloseYourIt.set_tag(value, value) },
          set_tags: -> { CloseYourIt.set_tags(value) },
          set_context: -> { CloseYourIt.set_context(value, value) },
          set_extra: -> { CloseYourIt.set_extra(value, value) },
          add_breadcrumb: -> { CloseYourIt.add_breadcrumb(message: value, category: value, data: value) },
          capture_exception: -> { CloseYourIt.capture_exception(value, contexts: value) },
          capture_message: -> { CloseYourIt.capture_message(value, level: value) },
          capture_event: -> { CloseYourIt.capture_event(value) },
          log: -> { CloseYourIt.log(value, value, attribute: value) },
          emit_log: -> { CloseYourIt.emit_log(value, value, source: value, attributes: value) },
          logger: -> { CloseYourIt.logger.info(value, attribute: value) },
          used: -> { CloseYourIt.used(value) },
          measure: -> { CloseYourIt.measure(value) { value } },
          configure_scope: -> { CloseYourIt.configure_scope { |scope| scope } },
          flush_logs: -> { CloseYourIt.flush_logs }
        }
        expect(calls.keys).to match_array(CloseYourIt.singleton_methods(false))
        calls.each do |name, call|
          expect(&call).not_to raise_error, "#{name} raised with hostile value ##{index}"
        end
        device = CloseYourIt.logger
        logger_calls = {
          named: -> { device.named(value) },
          add: -> { device.add(value, value, value) },
          log: -> { device.log(value, value, value) },
          :<< => -> { device << value },
          debug: -> { device.debug(value, data: value) },
          info: -> { device.info(value, data: value) },
          warn: -> { device.warn(value, data: value) },
          error: -> { device.error(value, data: value) },
          fatal: -> { device.fatal(value, data: value) }
        }
        expect(logger_calls.keys).to match_array(CloseYourIt::LogDevice.public_instance_methods(false))
        logger_calls.each do |name, call|
          expect(&call).not_to raise_error, "logger.#{name} raised with hostile value ##{index}"
        end
        # The scope accumulated so far must still turn into an event that actually reaches the
        # ingest: cleared only after the send is observed.
        expect { CloseYourIt.capture_exception(RuntimeError.new("after ##{index}")) }.not_to raise_error
        expect(WebMock).to(have_requested(:post, events_url).with { |req|
          JSON.parse(req.body).dig("exception", "values", -1, "value") == "after ##{index}"
        }, "the event after hostile value ##{index} was not sent")
        expect { CloseYourIt.clear_scope }.not_to raise_error, "clear_scope raised with hostile value ##{index}"
      end

      # What was dropped left a trace: a warning for wrong types, an error for internal failures.
      expect(internal_logger).to have_received(:warn).at_least(:once)
      expect(internal_logger).to have_received(:error).at_least(:once)
    end
  end

  # DOD-4 — an internal failure behind any entry point is absorbed and logged.
  describe "internal failures" do
    before { allow(CloseYourIt::Scope).to receive(:current).and_raise(RuntimeError, "scope down") }

    it "are absorbed by every scope function and written to the internal logger" do
      expect(CloseYourIt.set_user(id: 1)).to be_nil
      expect(CloseYourIt.set_tag("a", 1)).to be_nil
      expect(CloseYourIt.set_tags(a: 1)).to be_nil
      expect(CloseYourIt.set_context("a", { b: 1 })).to be_nil
      expect(CloseYourIt.set_extra("a", 1)).to be_nil
      expect(CloseYourIt.add_breadcrumb(message: "x")).to be_nil
      expect(CloseYourIt.configure_scope { raise "never yielded" }).to be_nil
      expect(CloseYourIt.capture_exception(RuntimeError.new("boom"))).to be_nil

      %w[set_user set_tag set_tags set_context set_extra add_breadcrumb configure_scope].each do |api|
        expect(internal_logger).to have_received(:error).with("CloseYourIt #{api}: RuntimeError: scope down")
      end
    end

    it "are absorbed by clear_scope" do
      allow(CloseYourIt::Scope).to receive(:reset!).and_raise(RuntimeError, "reset down")

      expect(CloseYourIt.clear_scope).to be_nil
      expect(internal_logger).to have_received(:error).with("CloseYourIt clear_scope: RuntimeError: reset down")
    end
  end

  describe "internal failures outside the scope" do
    it "absorbs lifecycle and lookup failures" do
      allow(CloseYourIt).to receive(:ensure_current_process!).and_raise("process down")
      expect { CloseYourIt.shutdown }.not_to raise_error
      expect { CloseYourIt.usage_registry }.not_to raise_error
      allow(CloseYourIt).to receive(:discard_inherited_client!).and_raise("fork down")
      expect { CloseYourIt.after_fork }.not_to raise_error
      allow(CloseYourIt).to receive(:logs_enabled?).and_raise("logs down")
      expect { CloseYourIt.logs_active? }.not_to raise_error
      allow(CloseYourIt.configuration).to receive(:validate!).and_raise("validation down")
      expect { CloseYourIt.send(:finish_configuration) }.not_to raise_error
      expect(internal_logger).to have_received(:error).at_least(:once)
    end

    it "absorbs logger failures before and after the application block" do
      allow(CloseYourIt).to receive(:logs_active?).and_raise("gate down")
      expect { CloseYourIt.logger.info("hello") }.not_to raise_error
      allow(CloseYourIt).to receive(:logs_active?).and_return(true)
      allow(CloseYourIt).to receive(:emit_log).and_raise("emit down")
      expect { CloseYourIt.logger.add(1) { "hello" } }.not_to raise_error
      expect(internal_logger).to have_received(:error).with(/CloseYourIt logger:/).twice
    end

    it "are absorbed by capture_exception, capture_event and capture_message" do
      allow(CloseYourIt::ErrorEvent).to receive(:from_exception).and_raise(RuntimeError, "build down")
      allow(CloseYourIt::MessageEvent).to receive(:new).and_raise(RuntimeError, "build down")
      allow(CloseYourIt::Client).to receive(:new).and_raise(RuntimeError, "client down")

      expect(CloseYourIt.capture_exception(RuntimeError.new("boom"))).to be_nil
      expect(CloseYourIt.capture_message("hello")).to be_nil
      expect(CloseYourIt.capture_event(Object.new)).to be_nil

      expect(internal_logger).to have_received(:error).with("CloseYourIt capture_exception: RuntimeError: build down")
      expect(internal_logger).to have_received(:error).with("CloseYourIt capture_message: RuntimeError: build down")
      expect(internal_logger).to have_received(:error).with("CloseYourIt capture_event: RuntimeError: client down")
    end

    it "are absorbed by log, emit_log, flush_logs and used" do
      allow(CloseYourIt::LogEvent).to receive(:new).and_raise(RuntimeError, "log down")
      expect(CloseYourIt.emit_log(:info, "x")).to be_nil

      allow(CloseYourIt).to receive(:emit_log).and_raise(RuntimeError, "emit down")
      expect(CloseYourIt.log(:info, "x")).to be_nil

      CloseYourIt.instance_variable_set(:@log_buffer, instance_double(CloseYourIt::LogBuffer, shutdown: nil))
      allow(CloseYourIt.instance_variable_get(:@log_buffer)).to receive(:flush).and_raise(RuntimeError, "flush down")
      expect(CloseYourIt.flush_logs).to be_nil
      CloseYourIt.instance_variable_set(:@log_buffer, nil)

      allow(CloseYourIt::UsageRegistry).to receive(:new).and_raise(RuntimeError, "usage down")
      expect(CloseYourIt.used("checkout.legacy")).to be_nil

      %w[emit_log log flush_logs usage_registry].each do |api|
        expect(internal_logger).to have_received(:error).with(/\ACloseYourIt #{api}: RuntimeError/)
      end
    end

    it "stay silent even when the error message itself raises" do
      evil = Class.new(StandardError) { def message = raise("no message") }
      allow(CloseYourIt::Scope).to receive(:current).and_raise(evil)

      expect { CloseYourIt.set_tag("a", 1) }.not_to raise_error
    end
  end

  # DOD-5 / scenario 6 — the guard never swallows what the app's own code raises.
  describe "errors raised by the app's own blocks" do
    let(:app_error) { Class.new(StandardError) }

    it "preserves the exact exception from initialization and Logger#add" do
      error = app_error.new("app").freeze
      expect { CloseYourIt.init { raise error } }.to raise_error { |caught| expect(caught).to equal(error) }
      initialize_client
      expect { CloseYourIt.logger.add(1) { raise error } }.to raise_error { |caught| expect(caught).to equal(error) }
    end

    it "preserves the result and error when the measurement clock fails" do
      allow(Process).to receive(:clock_gettime).and_raise("clock down")
      expect(CloseYourIt.measure("work") { :done }).to eq(:done)
      error = app_error.new("app")
      expect { CloseYourIt.measure("work") { raise error } }.to raise_error { |caught| expect(caught).to equal(error) }
    end

    it "reach the app untouched from configure_scope" do
      expect { CloseYourIt.configure_scope { raise app_error, "app" } }.to raise_error(app_error, "app")
    end

    it "reach the app untouched from measure" do
      expect { CloseYourIt.measure("checkout") { raise app_error, "app" } }.to raise_error(app_error, "app")
    end

    it "reach the app untouched from a logger block" do
      expect { CloseYourIt.logger.info { raise app_error, "app" } }.to raise_error(app_error, "app")
    end
  end
end
