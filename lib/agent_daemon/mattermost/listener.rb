# frozen_string_literal: true

require "net/http"
require "json"
require "uri"
require "time"

require "faye/websocket"

require_relative "metrics"
require_relative "work_item_store"
require_relative "checkpoint_store"
require_relative "reconciler"

module AgentDaemon
  module Mattermost
    # Per-runner WebSocket handler hosted inside the shared EventMachine reactor.
    # It does NOT own a thread; the Reactor creates the faye client and drives the
    # callbacks. Responsibilities: resolve the bot id once (blocking, in #prepare,
    # before the reactor loop), connect + authenticate (with auth timeout), track
    # WebSocket heartbeat/pong liveness (forcing reconnect on silence), filter
    # `posted` events (not-self + allowlisted DM sender or channel mention),
    # atomically de-dup & write `<post_id>.yml` via WorkItemStore, and optionally
    # coordinate an off-reactor REST Reconciler for missed-mention recovery.
    class Listener
      INITIAL_BACKOFF = 1
      MAX_BACKOFF = 30
      DEFAULT_HEARTBEAT_INTERVAL = 30
      DEFAULT_HEARTBEAT_TIMEOUT = 90
      DEFAULT_AUTH_TIMEOUT = 15
      DEFAULT_WATCHDOG_INTERVAL = 5

      DEFAULT_MONOTONIC_CLOCK = -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      DEFAULT_WALL_CLOCK = -> { Time.now.utc }

      def initialize(trigger_config, shutdown_flag, listener_id: nil, on_event: nil,
                     clock: DEFAULT_MONOTONIC_CLOCK, wall_clock: DEFAULT_WALL_CLOCK)
        @trigger_config = trigger_config
        @base_url = URI(trigger_config.fetch("base_url"))
        @token = trigger_config.fetch("token")
        @team = trigger_config.fetch("team")
        @channels = Array(trigger_config.fetch("channels"))
        @direct_users = Array(trigger_config["direct_users"])
        @input_dir = trigger_config.fetch("input_dir")
        @archive_dir = trigger_config.fetch("archive_dir")
        @failed_dir = trigger_config.fetch("failed_dir")
        @shutdown_flag = shutdown_flag
        @clock = clock
        @wall_clock = wall_clock

        @listener_id = listener_id || @base_url.host
        @metrics = Metrics.new(listener_id: @listener_id, on_event: on_event)

        heartbeat = trigger_config["heartbeat"].is_a?(Hash) ? trigger_config["heartbeat"] : {}
        @heartbeat_interval_seconds = heartbeat.fetch("interval_seconds", DEFAULT_HEARTBEAT_INTERVAL)
        @heartbeat_timeout_seconds = heartbeat.fetch("timeout_seconds", DEFAULT_HEARTBEAT_TIMEOUT)
        @auth_timeout_seconds = heartbeat.fetch("auth_timeout_seconds", DEFAULT_AUTH_TIMEOUT)
        @watchdog_interval_seconds = [DEFAULT_WATCHDOG_INTERVAL, @heartbeat_interval_seconds].min

        @reconciliation_config = trigger_config["reconciliation"].is_a?(Hash) ? trigger_config["reconciliation"] : {}
        @reconciliation_enabled = @reconciliation_config["enabled"] == true

        @work_item_store = WorkItemStore.new(
          input_dir: @input_dir,
          archive_dir: @archive_dir,
          failed_dir: @failed_dir
        )

        @checkpoint_store = if @reconciliation_enabled && @reconciliation_config["state_dir"].is_a?(String) && !@reconciliation_config["state_dir"].empty?
          CheckpointStore.new(
            state_dir: @reconciliation_config["state_dir"],
            listener_id: @listener_id,
            on_load_error: ->(err) { handle_state_error("load_checkpoint", err) }
          )
        end

        @bot_id = nil
        @team_id = nil
        @bot_username = nil
        @bot_mention_keys = []
        @backoff = INITIAL_BACKOFF
        @ws = nil
        @reconciler = nil

        @connection_id = 0
        @ping_seq = 0
        @authenticated = false
        @has_connected_once = false
        @stopping = false
        @reconnect_scheduled = false
        @last_confirmed_monotonic = nil

        @ping_timer = nil
        @watchdog_timer = nil
        @auth_timer = nil
        @reconnect_timer = nil
      end

      attr_reader :bot_id, :team_id, :bot_username, :bot_mention_keys, :backoff,
                  :listener_id, :metrics, :work_item_store, :checkpoint_store, :reconciler

      def ws_state
        @metrics.websocket_state
      end

      def metrics_snapshot
        @metrics.snapshot
      end

      # Blocking bot-id + team-id resolution. Called by the reactor BEFORE EM.run
      # so the reactor thread never blocks on network IO. Raises on failure so
      # the reactor can log-and-skip this listener.
      def prepare
        me = resolve_bot_profile
        @bot_id = me.fetch("id")
        @bot_username = me["username"]
        @bot_mention_keys = extract_mention_keys(me)
        @team_id = resolve_team_id

        if @reconciliation_enabled && @checkpoint_store
          @reconciler = Reconciler.new(
            @trigger_config,
            @shutdown_flag,
            work_item_store: @work_item_store,
            checkpoint_store: @checkpoint_store,
            metrics: @metrics,
            bot_id: @bot_id,
            team_id: @team_id,
            bot_mention_keys: @bot_mention_keys,
            listener_id: @listener_id,
            wall_clock: @wall_clock
          )
        end

        self
      end

      # Opens the faye client, wires callbacks, and starts the off-reactor REST
      # reconciler when enabled. Runs on the reactor thread.
      def start
        @stopping = false
        connect_websocket
        @reconciler&.start
        nil
      end

      # Stops WebSocket timers/connection cleanly inside the EventMachine loop.
      def stop_websocket
        @stopping = true
        @connection_id += 1
        @reconnect_scheduled = false
        cancel_connection_timers
        cancel_timer_safely(@reconnect_timer)
        @reconnect_timer = nil

        old_ws = @ws
        @ws = nil
        close_socket_safely(old_ws)
        @metrics.set_websocket_state(:disconnected)
        persist_health_quietly
        nil
      end

      # Full listener shutdown (safe to call after EM.run returns).
      def stop
        stop_websocket
        @reconciler&.stop
        nil
      end

      # Parses a raw WebSocket frame and routes it. Swallows non-JSON frames so a
      # malformed frame can never raise or write. Directly callable in tests.
      def on_message(raw)
        event = JSON.parse(raw)
        handle_event(event) if event.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end

      # Applies the route filter + de-dup and writes the work-item for a qualifying
      # `posted` event. Directly callable in tests.
      def handle_event(event)
        # `hello` confirms a successful authentication — connection bookkeeping
        # only, never a work-item. Reset the reconnect backoff here (not on open)
        # so a bad/expired token, which still opens the socket, keeps backing off.
        if event["event"] == "hello"
          handle_hello(@connection_id)
          return
        end

        record_activity

        return unless event["event"] == "posted"

        data = event["data"]
        return unless data.is_a?(Hash)

        post = parse_json_object(data["post"])
        return unless post

        post_id = post["id"]
        return unless post_id.is_a?(String) && !post_id.empty?

        return if post["user_id"] == @bot_id
        if data["channel_type"] == "D"
          return unless @direct_users.include?(username(data["sender_name"]))
        else
          return unless data["team_id"] == @team_id
          return unless @channels.include?(data["channel_name"])
          return unless mentions(data).include?(@bot_id)
        end

        write_work_item(post, data)
      end

      private

      def write_work_item(post, data)
        post_id = post["id"]
        outcome = @work_item_store.create_if_absent(
          post_id: post_id,
          message: post["message"],
          channel_id: post["channel_id"],
          root_id: post["root_id"],
          sender: data["sender_name"],
          channel_name: data["channel_name"],
          source: "websocket",
          created_at: @wall_clock.call.utc.iso8601
        )

        if outcome == :created
          @metrics.emit_event(
            "mattermost.work_item.created",
            level: :info,
            source: "websocket",
            post_id: post_id,
            channel_id: post["channel_id"],
            channel_name: data["channel_name"],
            sender: data["sender_name"]
          )
        else
          @metrics.increment_duplicates_prevented
          @metrics.emit_event(
            "mattermost.work_item.duplicate",
            level: :debug,
            source: "websocket",
            post_id: post_id,
            channel_id: post["channel_id"],
            channel_name: data["channel_name"]
          )
        end
      rescue StandardError => e
        handle_state_error("write_work_item", e, post_id: post["id"])
        raise
      end

      # data.mentions is a JSON-encoded string array of user ids, and is absent
      # when no one is mentioned (treat absent as empty).
      def mentions(data)
        parsed = parse_json_value(data["mentions"])
        parsed.is_a?(Array) ? parsed : []
      end

      def username(sender_name)
        sender_name.to_s.delete_prefix("@")
      end

      def extract_mention_keys(me)
        keys = []
        uname = me["username"].to_s.strip
        keys << "@#{uname}" unless uname.empty?

        props = me["notify_props"]
        if props.is_a?(Hash) && props["mention_keys"].is_a?(String)
          props["mention_keys"].split(",").each do |key|
            cleaned = key.strip
            keys << cleaned unless cleaned.empty?
          end
        end

        keys.uniq
      end

      def parse_json_object(raw)
        value = parse_json_value(raw)
        value.is_a?(Hash) ? value : nil
      end

      def parse_json_value(raw)
        return nil unless raw.is_a?(String) && !raw.empty?

        JSON.parse(raw)
      rescue JSON::ParserError
        nil
      end

      # ---- reactor-only wiring & health state machine ----

      def connect_websocket
        return if @stopping || @shutdown_flag.value

        cancel_connection_timers
        @connection_id += 1
        conn_id = @connection_id
        @authenticated = false
        @last_confirmed_monotonic = @clock.call
        @metrics.set_websocket_state(:connecting)

        @ws = build_client
        @ws.on(:open) { handle_open(conn_id) }
        @ws.on(:message) { |event| on_message(event.data) if conn_id == @connection_id }
        @ws.on(:close) { handle_close(conn_id) }
        @ws.on(:error) do |event|
          next unless conn_id == @connection_id

          @metrics.emit_event("mattermost.ws.error", level: :warn, error: event.message.to_s)
        end
      end

      def handle_open(conn_id = @connection_id)
        return unless conn_id == @connection_id

        @metrics.set_websocket_state(:authenticating)
        @last_confirmed_monotonic = @clock.call
        @metrics.emit_event("mattermost.ws.open", level: :info, auth_timeout_seconds: @auth_timeout_seconds)
        @ws.send(JSON.generate(seq: 1, action: "authentication_challenge", data: { token: @token }))

        cancel_timer_safely(@auth_timer)
        @auth_timer = schedule_once(@auth_timeout_seconds) { handle_auth_timeout(conn_id) }
        # Backoff is reset only once the server confirms auth with a `hello`
        # event (see #handle_hello), not here — a bad token still opens the
        # socket and would otherwise hot-loop at the 1s floor.
      end

      def handle_hello(conn_id = @connection_id)
        return unless conn_id == @connection_id

        cancel_timer_safely(@auth_timer)
        @auth_timer = nil

        @authenticated = true
        @backoff = INITIAL_BACKOFF
        @last_confirmed_monotonic = @clock.call
        @metrics.set_websocket_state(:connected)
        @metrics.record_confirmed(at: @wall_clock.call)
        persist_health_quietly

        after_reconnect = @has_connected_once
        @has_connected_once = true
        @metrics.emit_event("mattermost.ws.connected", level: :info, after_reconnect: after_reconnect)

        @reconciler&.trigger(:reconnect) if after_reconnect
        start_heartbeat_timers(conn_id) if @ws
      end

      def record_activity
        @last_confirmed_monotonic = @clock.call
        @metrics.record_confirmed(at: @wall_clock.call)
      end

      def start_heartbeat_timers(conn_id)
        cancel_timer_safely(@ping_timer)
        cancel_timer_safely(@watchdog_timer)

        @ping_timer = schedule_periodic(@heartbeat_interval_seconds) { send_ping(conn_id) }
        @watchdog_timer = schedule_periodic(@watchdog_interval_seconds) { check_heartbeat_timeout(conn_id) }
      end

      def send_ping(conn_id = @connection_id)
        return unless conn_id == @connection_id && @ws

        @ping_seq += 1
        @ws.ping(@ping_seq.to_s) { handle_pong(conn_id) }
      end

      def handle_pong(conn_id = @connection_id)
        return unless conn_id == @connection_id

        @last_confirmed_monotonic = @clock.call
        @metrics.record_pong(at: @wall_clock.call)
        persist_health_quietly
        @metrics.emit_event("mattermost.ws.pong", level: :debug)
      end

      def check_heartbeat_timeout(conn_id = @connection_id)
        return unless conn_id == @connection_id && @last_confirmed_monotonic

        elapsed = @clock.call - @last_confirmed_monotonic
        return unless elapsed >= @heartbeat_timeout_seconds

        @metrics.emit_event(
          "mattermost.ws.heartbeat_timeout",
          level: :warn,
          elapsed_seconds: elapsed.round(1),
          timeout_seconds: @heartbeat_timeout_seconds
        )
        force_reconnect!("heartbeat timeout after #{elapsed.round(1)}s")
      end

      def handle_auth_timeout(conn_id = @connection_id)
        return unless conn_id == @connection_id && !@authenticated

        @metrics.emit_event(
          "mattermost.ws.auth_timeout",
          level: :warn,
          auth_timeout_seconds: @auth_timeout_seconds
        )
        force_reconnect!("auth timeout after #{@auth_timeout_seconds}s")
      end

      def force_reconnect!(reason)
        old_ws = @ws
        @ws = nil
        @connection_id += 1
        @authenticated = false
        cancel_connection_timers
        close_socket_safely(old_ws)
        schedule_reconnect(reason)
      end

      def handle_close(conn_id = @connection_id)
        return unless conn_id == @connection_id

        @ws = nil
        @authenticated = false
        cancel_connection_timers
        schedule_reconnect("websocket closed")
      end

      def schedule_reconnect(reason)
        return if @stopping || @shutdown_flag.value
        return if @reconnect_scheduled

        @reconnect_scheduled = true
        delay = @backoff
        @backoff = [@backoff * 2, MAX_BACKOFF].min
        @metrics.set_websocket_state(:reconnecting)
        count = @metrics.increment_reconnect_count
        persist_health_quietly
        @metrics.emit_event(
          "mattermost.ws.reconnecting",
          level: :warn,
          reason: reason,
          delay_seconds: delay,
          reconnect_count: count
        )

        @reconnect_timer = schedule_once(delay) do
          @reconnect_timer = nil
          @reconnect_scheduled = false
          reconnect
        end
      end

      def reconnect
        return if @stopping || @shutdown_flag.value

        connect_websocket
      end

      def cancel_connection_timers
        %i[@ping_timer @watchdog_timer @auth_timer].each do |ivar|
          timer = instance_variable_get(ivar)
          cancel_timer_safely(timer)
          instance_variable_set(ivar, nil)
        end
      end

      def schedule_once(delay, &block)
        EM.add_timer(delay, &block)
      end

      def schedule_periodic(interval, &block)
        EM.add_periodic_timer(interval, &block)
      end

      def cancel_timer_safely(timer)
        return unless timer
        return unless defined?(EM) && EM.respond_to?(:reactor_running?) && EM.reactor_running?

        EM.cancel_timer(timer)
      end

      def close_socket_safely(ws)
        return unless ws

        ws.close
      rescue StandardError => e
        Log.warn("[#{log_tag}] failed to close websocket: #{e.class}: #{e.message}")
      end

      # Faye's built-in `ping:` sends pings with no pong check; we drive pings
      # ourselves via #send_ping so missing pongs trigger force_reconnect!.
      def build_client
        Faye::WebSocket::Client.new(websocket_url)
      end

      def websocket_url
        scheme = @base_url.scheme == "https" ? "wss" : "ws"
        port = @base_url.port
        host = port ? "#{@base_url.host}:#{port}" : @base_url.host
        "#{scheme}://#{host}/api/v4/websocket"
      end

      def log_tag
        "Mattermost::Listener #{@listener_id}"
      end

      def persist_health_quietly
        return unless @checkpoint_store

        @checkpoint_store.update_health(@metrics.snapshot)
      rescue StandardError => e
        handle_state_error("update_health", e)
      end

      def handle_state_error(stage, error, **extra)
        @metrics.increment_state_errors
        @metrics.emit_event(
          "mattermost.state.error",
          level: :error,
          stage: stage,
          error: "#{error.class}: #{error.message}",
          **extra
        )
      end

      # ---- blocking HTTP (prepare only) ----

      def resolve_bot_profile
        get_json("/api/v4/users/me")
      end

      def resolve_team_id
        get_json("/api/v4/teams/name/#{escape(@team)}").fetch("id")
      end

      def get_json(path)
        req = Net::HTTP::Get.new(path)
        req["Authorization"] = "Bearer #{@token}"
        req["Content-Type"] = "application/json"

        response = http.request(req)
        unless response.is_a?(Net::HTTPSuccess)
          raise "Mattermost GET #{path} returned #{response.code}: #{response.body}"
        end

        JSON.parse(response.body.to_s)
      end

      def escape(segment)
        URI.encode_www_form_component(segment)
      end

      def http
        h = Net::HTTP.new(@base_url.host, @base_url.port)
        h.use_ssl = @base_url.scheme == "https"
        h.open_timeout = 10
        h.read_timeout = 10
        h
      end
    end
  end
end
