# frozen_string_literal: true

require_relative "payload_budget"

module CloseYourIt
  # Combines Transport + BackgroundWorker: applies `before_send` and dispatches
  # the send fire-and-forget.
  class Client
    # Log cap per single request to /logs. The backend rejects a batch beyond this limit
    # (413 R413-LOG-002) dropping the WHOLE request — and the buffer has already been drained → lost
    # logs. Must stay ≤ the server limit (backend LOGS_MAX_BATCH = 1000). See #flush_logs.
    LOGS_MAX_BATCH = 1000
    USAGE_MAX_SYMBOLS = 5000 # Api::V1::UsagesController::MAX_SYMBOLS_PER_FLUSH

    def initialize(configuration)
      @configuration = configuration
      @worker = BackgroundWorker.new(
        threads: configuration.async_threads,
        max_queue: configuration.background_worker_max_queue
      )
      # A synchronous worker sends on the app's thread: no retry there, a wait would slow the app
      # down (CYRB-44).
      @transport = Transport.new(configuration, retries: @worker.synchronous? ? 0 : Transport::MAX_RETRIES)
    end

    def capture_event(event)
      payload = event.to_h
      payload = @configuration.before_send.call(payload) if @configuration.before_send
      if payload.nil?
        # before_send dropped the event (returned nil): an intentional drop, made visible (CYRB-12).
        CloseYourIt.stats.increment(:dropped)
        CloseYourIt.notify_diagnostic(:drop, reason: :before_send)
        return nil
      end

      payload, = PayloadBudget.measure(payload)
      path = event.ingest_path(@configuration.project_id)
      accepted = @worker.perform { @transport.send_event(payload, path: path) }
      if accepted
        CloseYourIt.stats.increment(:enqueued)
        CloseYourIt.notify_diagnostic(:enqueue, path: path)
      end
      payload
    rescue StandardError => e
      # Telemetry must NEVER propagate into the host app's path: capture_event is called by the
      # sql.active_record subscriber, which runs on the query's thread. to_h (scrubber on a malformed
      # bind) and before_send are evaluated here synchronously → if they raise, we absorb, log and
      # drop the event instead of disturbing the host query. See CYRB-2.
      CloseYourIt.internal_log(:error, "CloseYourIt client: #{e.class}: #{e.message}")
      CloseYourIt.stats.increment(:dropped)
      CloseYourIt.notify_diagnostic(:drop, reason: :error, error: e.class.name)
      nil
    end

    # Sends a batch of logs as an ARRAY to /logs (the endpoint accepts a single item or an array).
    # before_send is applied to each payload; dropped ones (nil) are not sent. Payloads beyond
    # LOGS_MAX_BATCH or the JSON byte limit are split into separate POSTs without reordering entries.
    def flush_logs(events)
      return nil if events.nil? || events.empty?

      entries = events.filter_map { |event| build_log_payload(event) }
      return nil if entries.empty?

      path = events.first.ingest_path(@configuration.project_id)
      PayloadBudget.each_batch(entries, LOGS_MAX_BATCH) do |chunk|
        accepted = @worker.perform { @transport.send_event(chunk, path: path) }
        next unless accepted

        CloseYourIt.stats.increment(:enqueued)
        CloseYourIt.notify_diagnostic(:enqueue, path: path, batch: chunk.size)
      end
      entries.map(&:first)
    end

    # CYSK-29 — the usage telemetry flush: ONE POST per window, a payload free of user data by
    # construction (route = Controller#action). Fire-and-forget via the worker, like everything else.
    def flush_usage(symbols:, truncated:, window_started_at:, window_ended_at:)
      payload = {
        environment: @configuration.environment.to_s,
        release: @configuration.release,
        sdk: { name: "closeyourit-ruby", version: CloseYourIt::VERSION },
        window_started_at: window_started_at, window_ended_at: window_ended_at,
        truncated: truncated || symbols.size > USAGE_MAX_SYMBOLS, symbols: symbols.first(USAGE_MAX_SYMBOLS)
      }
      payload, = PayloadBudget.measure(payload)
      path = "/api/v1/projects/#{@configuration.project_id}/usages"
      accepted = @worker.perform { @transport.send_event(payload, path: path) }
      CloseYourIt.notify_diagnostic(:enqueue, path: path, batch: (payload[:symbols] || payload["symbols"]).size) if accepted
      payload
    end

    # Retries stop BEFORE the drain: a pending wait ends at once, so the drain lasts what it did
    # without retries (CYRB-44).
    def shutdown
      @transport.stop_retries!
      @worker.shutdown(@configuration.shutdown_timeout)
    end

    private

    # Builds the payload of ONE log entry. `to_h` (scrubber on a non-UTF-8 byte) and `before_send`
    # may raise: here the buffer has already been drained, so a single broken entry evaluated together
    # with the others would take the whole batch of healthy entries with it. Each entry is isolated
    # and dropped on its own, like the JS client does (CYRB-24). `nil` = entry not to send, already counted.
    # The entry is also serialized ON ITS OWN here: Transport#post encodes the whole chunk at once, so
    # one value JSON cannot encode (a binary string put back by before_send, a NaN…) would make the
    # chunk raise and lose every healthy entry in it (CYRB-32). The Scrubber already repairs invalid
    # UTF-8; this probe is the net for what it cannot foresee.
    def build_log_payload(event)
      payload = event.to_h
      payload = @configuration.before_send.call(payload) if @configuration.before_send
      # Each entry must fit by itself with the enclosing array brackets.
      return PayloadBudget.measure(payload, limit: PayloadBudget::MAX_BYTES - 2) unless payload.nil?

      # Intentional before_send drop: counted as in #capture_event, otherwise it would silently
      # disappear from the counters (CYRB-12).
      CloseYourIt.stats.increment(:dropped)
      CloseYourIt.notify_diagnostic(:drop, reason: :before_send)
      nil
    rescue StandardError => e
      CloseYourIt.internal_log(:error, "CloseYourIt client: log dropped — #{e.class}: #{e.message}")
      CloseYourIt.stats.increment(:dropped)
      CloseYourIt.notify_diagnostic(:drop, reason: :error, error: e.class.name)
      nil
    end
  end
end
