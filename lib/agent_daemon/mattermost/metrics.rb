# frozen_string_literal: true

require "json"
require "time"

module AgentDaemon
  module Mattermost
    # Thread-safe per-listener health/delivery metrics and structured event
    # emitter. Stdlib only; intentionally does not push unknown event types
    # onto the Supervisor's EventBus (History::Writer logs warnings for types
    # outside its lifecycle/restart vocabulary).
    class Metrics
      attr_reader :listener_id

      def initialize(listener_id:, on_event: nil)
        @listener_id = listener_id.to_s
        @on_event = on_event
        @mutex = Mutex.new

        @websocket_state = :disconnected
        @last_pong_at = nil
        @last_confirmed_at = nil
        @reconnect_count = 0
        @last_reconcile_at = nil
        @recovered_mentions = 0
        @duplicates_prevented = 0
        @stale_skips = 0
        @rest_errors = 0
        @state_errors = 0
      end

      def set_websocket_state(state)
        @mutex.synchronize { @websocket_state = state.to_sym }
      end

      def websocket_state
        @mutex.synchronize { @websocket_state }
      end

      def record_pong(at: Time.now.utc)
        stamp = format_time(at)
        @mutex.synchronize do
          @last_pong_at = stamp
          @last_confirmed_at = stamp
        end
      end

      def record_confirmed(at: Time.now.utc)
        stamp = format_time(at)
        @mutex.synchronize { @last_confirmed_at = stamp }
      end

      def increment_reconnect_count(by = 1)
        @mutex.synchronize { @reconnect_count += by }
      end

      def record_reconcile_success(at: Time.now.utc)
        stamp = format_time(at)
        @mutex.synchronize { @last_reconcile_at = stamp }
      end

      def increment_recovered_mentions(by = 1)
        @mutex.synchronize { @recovered_mentions += by }
      end

      def increment_duplicates_prevented(by = 1)
        @mutex.synchronize { @duplicates_prevented += by }
      end

      def increment_stale_skips(by = 1)
        @mutex.synchronize { @stale_skips += by }
      end

      def increment_rest_errors(by = 1)
        @mutex.synchronize { @rest_errors += by }
      end

      def increment_state_errors(by = 1)
        @mutex.synchronize { @state_errors += by }
      end

      def snapshot
        @mutex.synchronize do
          {
            "listener_id" => @listener_id,
            "websocket_state" => @websocket_state.to_s,
            "last_pong_at" => @last_pong_at,
            "last_confirmed_at" => @last_confirmed_at,
            "reconnect_count" => @reconnect_count,
            "last_reconcile_at" => @last_reconcile_at,
            "recovered_mentions" => @recovered_mentions,
            "duplicates_prevented" => @duplicates_prevented,
            "stale_skips" => @stale_skips,
            "rest_errors" => @rest_errors,
            "state_errors" => @state_errors
          }
        end
      end

      def emit_event(event_name, component: "Listener", level: :info, **fields)
        payload = {
          "event" => event_name.to_s,
          "listener_id" => @listener_id,
          "at" => Time.now.utc.iso8601
        }
        fields.each { |k, v| payload[k.to_s] = v }

        Log.public_send(level, "[Mattermost::#{component} #{@listener_id}] event=#{event_name} #{JSON.generate(payload)}")

        if @on_event
          begin
            @on_event.call(payload)
          rescue StandardError => e
            Log.warn("[Mattermost::#{component} #{@listener_id}] on_event callback error: #{e.class}: #{e.message}")
          end
        end

        payload
      end

      private

      def format_time(value)
        value.respond_to?(:utc) ? value.utc.iso8601 : value.to_s
      end
    end
  end
end
