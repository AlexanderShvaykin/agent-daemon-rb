# frozen_string_literal: true

require "json"
require "net/http"
require "time"
require "uri"

module AgentDaemon
  module Mattermost
    # Periodically reconciles configured Mattermost channels (and allowlisted
    # direct-message channels) via the REST API to recover mentions missed by
    # the WebSocket stream (silent disconnects, reconnect gaps, supervisor
    # downtime).
    #
    # Runs strictly outside the EventMachine reactor in its own per-listener
    # background thread so a hung REST API never stalls the reactor or any
    # other listener.
    class Reconciler
      DEFAULT_INTERVAL_SECONDS = 60
      DEFAULT_OVERLAP_SECONDS = 60
      DEFAULT_MAX_REPLAY_AGE_SECONDS = 1800
      DEFAULT_PER_PAGE = 200
      DEFAULT_MAX_PAGES = 50
      DEFAULT_HTTP_TIMEOUT = 10

      def initialize(trigger_config, shutdown_flag, work_item_store:, checkpoint_store:, metrics:,
                     bot_id:, team_id:, bot_mention_keys: [], listener_id: nil,
                     wall_clock: -> { Time.now.utc },
                     per_page: DEFAULT_PER_PAGE, max_pages: DEFAULT_MAX_PAGES,
                     open_timeout: DEFAULT_HTTP_TIMEOUT, read_timeout: DEFAULT_HTTP_TIMEOUT)
        @base_url = URI(trigger_config.fetch("base_url"))
        @token = trigger_config.fetch("token")
        @channels = Array(trigger_config["channels"])
        @direct_users = Array(trigger_config["direct_users"])
        @shutdown_flag = shutdown_flag

        reconcile_cfg = trigger_config["reconciliation"].is_a?(Hash) ? trigger_config["reconciliation"] : {}
        @interval_seconds = reconcile_cfg.fetch("interval_seconds", DEFAULT_INTERVAL_SECONDS)
        @overlap_seconds = reconcile_cfg.fetch("overlap_seconds", DEFAULT_OVERLAP_SECONDS)
        @max_replay_age_seconds = reconcile_cfg.fetch("max_replay_age_seconds", DEFAULT_MAX_REPLAY_AGE_SECONDS)

        @work_item_store = work_item_store
        @checkpoint_store = checkpoint_store
        @metrics = metrics
        @bot_id = bot_id
        @team_id = team_id
        @bot_mention_keys = Array(bot_mention_keys).reject { |k| k.to_s.empty? }.uniq
        @listener_id = listener_id || @base_url.host
        @wall_clock = wall_clock
        @per_page = per_page
        @max_pages = max_pages
        @open_timeout = open_timeout
        @read_timeout = read_timeout

        @targets_cache = {}
        @user_cache = {}
        @wakeup_mutex = Mutex.new
        @wakeup_cv = ConditionVariable.new
        @pending_reason = nil
        @stop_requested = false
        @thread = nil
      end

      def start
        return @thread if @thread&.alive?

        @wakeup_mutex.synchronize do
          @stop_requested = false
          @pending_reason = :startup
        end

        @thread = Thread.new do
          Thread.current.name = "mattermost-reconciler:#{@listener_id}"
          run_loop
        end
      end

      # Non-blocking signal (safe to call from the EventMachine reactor thread).
      def trigger(reason = :manual)
        @wakeup_mutex.synchronize do
          @pending_reason ||= reason
          @wakeup_cv.signal
        end
      end

      def stop(timeout: 5)
        @wakeup_mutex.synchronize do
          @stop_requested = true
          @wakeup_cv.signal
        end
        return unless @thread

        @thread.join(timeout)
        @thread = nil
      end

      def running?
        !@thread.nil? && @thread.alive?
      end

      # Runs a single synchronous reconciliation pass across all configured
      # channels and direct-message allowlist targets.
      def reconcile_once(reason: :periodic)
        had_error = false
        recovered = 0
        duplicates = 0
        stale = 0

        targets = resolve_targets
        had_error = true if targets[:error]

        targets[:list].each do |target|
          break if stopping?

          result = reconcile_target(target)
          had_error ||= result[:error]
          recovered += result[:recovered]
          duplicates += result[:duplicates]
          stale += result[:stale]
        end

        @metrics.record_reconcile_success(at: @wall_clock.call) unless had_error
        persist_health_quietly
        @metrics.emit_event(
          "mattermost.reconcile.completed",
          component: "Reconciler",
          level: had_error ? :warn : :info,
          reason: reason.to_s,
          had_error: had_error,
          recovered: recovered,
          duplicates: duplicates,
          stale_skips: stale
        )

        {
          ok: !had_error,
          recovered: recovered,
          duplicates: duplicates,
          stale_skips: stale
        }
      end

      private

      def run_loop
        last_run_at = nil

        until stopping?
          reason = next_reason(last_run_at)
          unless reason
            wait_for_wakeup
            next
          end

          last_run_at = monotonic_now
          begin
            reconcile_once(reason: reason)
          rescue StandardError => e
            @metrics.increment_rest_errors
            persist_health_quietly
            @metrics.emit_event(
              "mattermost.reconcile.rest_error",
              component: "Reconciler",
              level: :error,
              reason: reason.to_s,
              error: "#{e.class}: #{e.message}"
            )
          end
        end
      end

      def next_reason(last_run_at)
        @wakeup_mutex.synchronize do
          if @pending_reason
            reason = @pending_reason
            @pending_reason = nil
            return reason
          end
        end

        return :startup if last_run_at.nil?
        return :periodic if (monotonic_now - last_run_at) >= @interval_seconds

        nil
      end

      def wait_for_wakeup
        @wakeup_mutex.synchronize do
          return if @stop_requested || @pending_reason || @shutdown_flag.value

          @wakeup_cv.wait(@wakeup_mutex, 1)
        end
      end

      def stopping?
        @shutdown_flag.value || @wakeup_mutex.synchronize { @stop_requested }
      end

      def monotonic_now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def resolve_targets
        list = []
        had_error = false

        @channels.each do |channel_name|
          key = [:channel, channel_name]
          cached = @targets_cache[key]
          if cached
            list << cached
            next
          end

          begin
            data = get_json("/api/v4/teams/#{escape(@team_id)}/channels/name/#{escape(channel_name)}")
            target = {
              channel_id: data.fetch("id"),
              channel_name: data["name"] || channel_name,
              channel_type: "O"
            }
            @targets_cache[key] = target
            list << target
          rescue StandardError => e
            had_error = true
            @metrics.increment_rest_errors
            @metrics.emit_event(
              "mattermost.reconcile.rest_error",
              component: "Reconciler",
              level: :warn,
              channel_name: channel_name,
              stage: "resolve_channel",
              error: "#{e.class}: #{e.message}"
            )
          end
        end

        @direct_users.each do |raw_username|
          username = normalize_username(raw_username)
          key = [:dm, username]
          cached = @targets_cache[key]
          if cached
            list << cached
            next
          end

          begin
            user = get_json("/api/v4/users/username/#{escape(username)}")
            user_id = user.fetch("id")
            channel = post_json("/api/v4/channels/direct", [@bot_id, user_id])
            target = {
              channel_id: channel.fetch("id"),
              channel_name: channel["name"] || "dm:#{username}",
              channel_type: "D",
              direct_user_id: user_id,
              sender_name: "@#{username}"
            }
            @targets_cache[key] = target
            list << target
          rescue StandardError => e
            had_error = true
            @metrics.increment_rest_errors
            @metrics.emit_event(
              "mattermost.reconcile.rest_error",
              component: "Reconciler",
              level: :warn,
              direct_user: username,
              stage: "resolve_dm",
              error: "#{e.class}: #{e.message}"
            )
          end
        end

        { list: list, error: had_error }
      end

      def reconcile_target(target)
        channel_id = target[:channel_id]
        channel_name = target[:channel_name]
        stats = { error: false, recovered: 0, duplicates: 0, stale: 0 }

        now = @wall_clock.call
        now_ms = (now.to_f * 1000).to_i
        cursor_ms = @checkpoint_store.cursor_for(channel_id)

        # First enable: anchor cursor at "now" and skip historical backlog.
        if cursor_ms.nil?
          begin
            @checkpoint_store.set_cursor(channel_id, now_ms, channel_name: channel_name)
          rescue StandardError => e
            stats[:error] = true
            record_state_error(channel_name, "init_cursor", e)
          end
          return stats
        end

        since_ms = [cursor_ms - (@overlap_seconds * 1000), 0].max

        begin
          posts = fetch_channel_posts_since(channel_id, since_ms)
        rescue StandardError => e
          stats[:error] = true
          @metrics.increment_rest_errors
          @metrics.emit_event(
            "mattermost.reconcile.rest_error",
            component: "Reconciler",
            level: :warn,
            channel_id: channel_id,
            channel_name: channel_name,
            stage: "fetch_posts",
            error: "#{e.class}: #{e.message}"
          )
          return stats
        end

        candidates = posts.select { |post| post["create_at"].to_i >= since_ms }
                          .sort_by { |post| [post["create_at"].to_i, post["id"].to_s] }

        candidates.each do |post|
          next unless qualifying_post?(post, target)

          post_id = post["id"]

          # Dedup before replay-age check so already-processed posts in done/failed
          # are never logged as stale skips on overlap polls or restarts.
          if @work_item_store.already_seen?(post_id)
            stats[:duplicates] += 1
            @metrics.increment_duplicates_prevented
            @metrics.emit_event(
              "mattermost.work_item.duplicate",
              component: "Reconciler",
              level: :debug,
              source: "reconciler",
              post_id: post_id,
              channel_id: channel_id,
              channel_name: channel_name
            )
            next
          end

          age_seconds = (now_ms - post["create_at"].to_i) / 1000.0
          if age_seconds > @max_replay_age_seconds
            unless @checkpoint_store.stale_skip_recorded?(post_id)
              root_id = post["root_id"]
              root_id = post_id if root_id.nil? || root_id.empty?
              sender = resolve_sender_best_effort(post["user_id"], target)
              entry = {
                "post_id" => post_id,
                "channel_id" => channel_id,
                "channel_name" => channel_name,
                "root_id" => root_id,
                "sender" => sender,
                "post_created_at" => Time.at(post["create_at"].to_i / 1000.0).utc.iso8601,
                "detected_at" => now.utc.iso8601,
                "age_seconds" => age_seconds.round,
                "max_replay_age_seconds" => @max_replay_age_seconds
              }
              begin
                @checkpoint_store.record_stale_skip(entry)
                stats[:stale] += 1
                @metrics.increment_stale_skips
                @metrics.emit_event(
                  "mattermost.reconcile.stale_skip",
                  component: "Reconciler",
                  level: :warn,
                  post_id: post_id,
                  channel_id: channel_id,
                  channel_name: channel_name,
                  root_id: root_id,
                  age_seconds: entry["age_seconds"],
                  max_replay_age_seconds: @max_replay_age_seconds
                )
              rescue StandardError => e
                stats[:error] = true
                record_state_error(channel_name, "record_stale_skip", e)
              end
            end
            next
          end

          begin
            sender = resolve_sender(post["user_id"], target)
          rescue StandardError => e
            stats[:error] = true
            @metrics.increment_rest_errors
            @metrics.emit_event(
              "mattermost.reconcile.rest_error",
              component: "Reconciler",
              level: :warn,
              channel_id: channel_id,
              channel_name: channel_name,
              post_id: post_id,
              stage: "resolve_sender",
              error: "#{e.class}: #{e.message}"
            )
            next
          end

          begin
            outcome = @work_item_store.create_if_absent(
              post_id: post_id,
              message: post["message"],
              channel_id: post["channel_id"] || channel_id,
              root_id: post["root_id"],
              sender: sender,
              channel_name: channel_name,
              source: "reconciler",
              created_at: now.utc.iso8601
            )
            if outcome == :created
              stats[:recovered] += 1
              @metrics.increment_recovered_mentions
              @metrics.emit_event(
                "mattermost.reconcile.recovered",
                component: "Reconciler",
                level: :info,
                post_id: post_id,
                channel_id: channel_id,
                channel_name: channel_name,
                sender: sender
              )
            else
              stats[:duplicates] += 1
              @metrics.increment_duplicates_prevented
              @metrics.emit_event(
                "mattermost.work_item.duplicate",
                component: "Reconciler",
                level: :debug,
                source: "reconciler",
                post_id: post_id,
                channel_id: channel_id,
                channel_name: channel_name
              )
            end
          rescue StandardError => e
            stats[:error] = true
            @metrics.increment_state_errors
            @metrics.emit_event(
              "mattermost.work_item.write_error",
              component: "Reconciler",
              level: :error,
              post_id: post_id,
              channel_id: channel_id,
              channel_name: channel_name,
              error: "#{e.class}: #{e.message}"
            )
          end
        end

        unless stats[:error]
          max_post_ms = candidates.map { |post| post["create_at"].to_i }.max
          new_cursor_ms = [cursor_ms, now_ms, max_post_ms].compact.max
          begin
            @checkpoint_store.set_cursor(channel_id, new_cursor_ms, channel_name: channel_name)
          rescue StandardError => e
            stats[:error] = true
            record_state_error(channel_name, "set_cursor", e)
          end
        end

        stats
      end

      def fetch_channel_posts_since(channel_id, since_ms)
        posts_by_id = {}
        pages = 0

        data = get_json("/api/v4/channels/#{escape(channel_id)}/posts?since=#{since_ms}&per_page=#{@per_page}")
        pages += 1
        order = Array(data["order"])
        page_posts = data["posts"].is_a?(Hash) ? data["posts"] : {}
        added = merge_posts(posts_by_id, page_posts)

        while pages < @max_pages && !order.empty? && added.positive?
          oldest_id, oldest_create_at = oldest_post_in_order(order, page_posts)
          break if oldest_id.nil? || oldest_create_at.nil?

          should_continue = order.size >= @per_page || (!data["prev_post_id"].to_s.empty? && oldest_create_at >= since_ms)
          break unless should_continue && oldest_create_at >= since_ms

          data = get_json("/api/v4/channels/#{escape(channel_id)}/posts?before=#{escape(oldest_id)}&per_page=#{@per_page}")
          pages += 1
          order = Array(data["order"])
          page_posts = data["posts"].is_a?(Hash) ? data["posts"] : {}
          added = merge_posts(posts_by_id, page_posts)
        end

        fetch_thread_replies(posts_by_id, since_ms)
        posts_by_id.values
      end

      def fetch_thread_replies(posts_by_id, since_ms)
        roots = posts_by_id.values.select do |post|
          post["root_id"].to_s.empty? &&
            (post["last_reply_at"].to_i >= since_ms ||
              (post["reply_count"].to_i.positive? && post["update_at"].to_i >= since_ms))
        end

        roots.each do |root|
          root_id = root["id"]
          next if root_id.to_s.empty?

          from_post = nil
          from_create_at = nil
          pages = 0

          while pages < @max_pages
            query = ["perPage=#{@per_page}"]
            query << "fromPost=#{escape(from_post)}" if from_post
            query << "fromCreateAt=#{from_create_at}" if from_create_at
            data = get_json("/api/v4/posts/#{escape(root_id)}/thread?#{query.join('&')}")
            pages += 1

            page_posts = data["posts"].is_a?(Hash) ? data["posts"] : {}
            added = merge_posts(posts_by_id, page_posts)
            break unless data["has_next"] == true && added.positive?

            order = Array(data["order"])
            next_post_id = order.last
            next_post = page_posts[next_post_id]
            break unless next_post_id && next_post

            from_post = next_post_id
            from_create_at = next_post["create_at"].to_i
          end
        end
      end

      def merge_posts(target, page_posts)
        added = 0
        page_posts.each do |id, post|
          next unless post.is_a?(Hash)
          next if target.key?(id)

          target[id] = post
          added += 1
        end
        added
      end

      def oldest_post_in_order(order, page_posts)
        oldest = order.filter_map { |id| page_posts[id] }.min_by { |post| post["create_at"].to_i }
        return [nil, nil] unless oldest

        [oldest["id"], oldest["create_at"].to_i]
      end

      def qualifying_post?(post, target)
        post_id = post["id"]
        return false unless post_id.is_a?(String) && !post_id.empty?
        return false if post["delete_at"].to_i.positive?
        return false unless post["type"].to_s.empty?
        return false if post["user_id"] == @bot_id

        if target[:channel_type] == "D"
          post["user_id"] == target[:direct_user_id]
        else
          mentions_bot?(post)
        end
      end

      def mentions_bot?(post)
        raw_mentions = if post.key?("mentions")
          post["mentions"]
        elsif post["metadata"].is_a?(Hash) && post["metadata"].key?("mentions")
          post["metadata"]["mentions"]
        end

        unless raw_mentions.nil?
          parsed = parse_mentions(raw_mentions)
          return parsed.include?(@bot_id)
        end

        message = post["message"].to_s
        return false if message.empty? || @bot_mention_keys.empty?

        @bot_mention_keys.any? do |key|
          message.match?(/(?:\A|[^A-Za-z0-9._-])#{Regexp.escape(key)}(?![A-Za-z0-9_-]|\.[A-Za-z0-9_-])/i)
        end
      end

      def parse_mentions(raw)
        return raw if raw.is_a?(Array)
        return [] unless raw.is_a?(String) && !raw.empty?

        parsed = JSON.parse(raw)
        parsed.is_a?(Array) ? parsed : []
      rescue JSON::ParserError
        []
      end

      def resolve_sender(user_id, target)
        return target[:sender_name] if target[:channel_type] == "D" && target[:sender_name]
        return "" if user_id.to_s.empty?

        cached = @user_cache[user_id]
        return cached if cached

        response = http_request(Net::HTTP::Get.new("/api/v4/users/#{escape(user_id)}"))
        if response.code == "404"
          return user_id
        end
        unless response.is_a?(Net::HTTPSuccess)
          raise "Mattermost GET /api/v4/users/#{user_id} returned #{response.code}: #{response.body}"
        end

        data = JSON.parse(response.body.to_s)
        username = data["username"].to_s
        sender = username.empty? ? user_id : "@#{normalize_username(username)}"
        @user_cache[user_id] = sender
      end

      def resolve_sender_best_effort(user_id, target)
        resolve_sender(user_id, target)
      rescue StandardError
        user_id.to_s
      end

      def normalize_username(raw)
        raw.to_s.delete_prefix("@")
      end

      def record_state_error(channel_name, stage, error)
        @metrics.increment_state_errors
        @metrics.emit_event(
          "mattermost.state.error",
          component: "Reconciler",
          level: :error,
          channel_name: channel_name,
          stage: stage,
          error: "#{error.class}: #{error.message}"
        )
      end

      def persist_health_quietly
        @checkpoint_store.update_health(@metrics.snapshot)
      rescue StandardError => e
        record_state_error(nil, "update_health", e)
      end

      def get_json(path)
        response = http_request(Net::HTTP::Get.new(path))
        unless response.is_a?(Net::HTTPSuccess)
          raise "Mattermost GET #{path} returned #{response.code}: #{response.body}"
        end

        JSON.parse(response.body.to_s)
      end

      def post_json(path, body)
        req = Net::HTTP::Post.new(path)
        req["Content-Type"] = "application/json"
        req.body = JSON.generate(body)
        response = http_request(req)
        unless response.is_a?(Net::HTTPSuccess)
          raise "Mattermost POST #{path} returned #{response.code}: #{response.body}"
        end

        JSON.parse(response.body.to_s)
      end

      def http_request(req)
        req["Authorization"] = "Bearer #{@token}"
        req["Content-Type"] ||= "application/json"
        build_http.request(req)
      end

      def build_http
        h = Net::HTTP.new(@base_url.host, @base_url.port)
        h.use_ssl = @base_url.scheme == "https"
        h.open_timeout = @open_timeout
        h.read_timeout = @read_timeout
        h
      end

      def escape(segment)
        URI.encode_www_form_component(segment.to_s)
      end
    end
  end
end
