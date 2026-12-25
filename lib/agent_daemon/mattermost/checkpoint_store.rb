# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "time"

module AgentDaemon
  module Mattermost
    # Atomic JSON checkpoint & operational state store scoped to one listener.
    # Persists per-channel cursors (ms epoch), stale skipped post records (for
    # manual review), and the latest health/metrics snapshot.
    class CheckpointStore
      SCHEMA_VERSION = 1
      DEFAULT_MAX_STALE_SKIPS = 500

      attr_reader :path, :listener_id

      def initialize(state_dir:, listener_id:, max_stale_skips: DEFAULT_MAX_STALE_SKIPS, on_load_error: nil)
        @state_dir = state_dir
        @listener_id = listener_id.to_s
        @max_stale_skips = max_stale_skips
        @on_load_error = on_load_error
        @path = ::File.join(@state_dir, "#{safe_filename(@listener_id)}.json")
        @mutex = Mutex.new
        @state = empty_state
        load_state
      end

      def cursor_for(channel_id)
        @mutex.synchronize do
          entry = @state["channels"][channel_id.to_s]
          entry.is_a?(Hash) ? entry["cursor_ms"] : nil
        end
      end

      def set_cursor(channel_id, cursor_ms, channel_name: nil)
        ms = Integer(cursor_ms)
        @mutex.synchronize do
          key = channel_id.to_s
          existing = @state["channels"][key]
          existing_ms = existing.is_a?(Hash) ? existing["cursor_ms"] : nil
          new_ms = existing_ms ? [existing_ms, ms].max : ms
          now_iso = Time.now.utc.iso8601

          entry = {
            "channel_name" => channel_name || (existing.is_a?(Hash) ? existing["channel_name"] : nil),
            "cursor_ms" => new_ms,
            "updated_at" => now_iso
          }

          prev = @state["channels"].key?(key) ? @state["channels"][key] : :__absent__
          prev_updated_at = @state["updated_at"]
          @state["channels"][key] = entry
          @state["updated_at"] = now_iso
          begin
            persist_locked
          rescue StandardError
            if prev == :__absent__
              @state["channels"].delete(key)
            else
              @state["channels"][key] = prev
            end
            @state["updated_at"] = prev_updated_at
            raise
          end
          new_ms
        end
      end

      def stale_skip_recorded?(post_id)
        @mutex.synchronize do
          @state["stale_skips"].key?(post_id.to_s)
        end
      end

      def record_stale_skip(entry)
        post_id = entry.fetch("post_id").to_s
        @mutex.synchronize do
          prev_skips = @state["stale_skips"].dup
          prev_updated_at = @state["updated_at"]

          @state["stale_skips"][post_id] = entry.dup
          while @state["stale_skips"].size > @max_stale_skips
            @state["stale_skips"].shift
          end
          @state["updated_at"] = Time.now.utc.iso8601

          begin
            persist_locked
          rescue StandardError
            @state["stale_skips"] = prev_skips
            @state["updated_at"] = prev_updated_at
            raise
          end
          entry
        end
      end

      def stale_skips
        @mutex.synchronize do
          @state["stale_skips"].transform_values(&:dup)
        end
      end

      def update_health(metrics_hash)
        @mutex.synchronize do
          prev_health = @state["health"]
          prev_updated_at = @state["updated_at"]
          @state["health"] = metrics_hash.dup
          @state["updated_at"] = Time.now.utc.iso8601
          begin
            persist_locked
          rescue StandardError
            @state["health"] = prev_health
            @state["updated_at"] = prev_updated_at
            raise
          end
        end
      end

      def snapshot
        @mutex.synchronize { JSON.parse(JSON.generate(@state)) }
      end

      private

      def safe_filename(raw)
        raw.gsub(":", "--").gsub(/[^A-Za-z0-9._-]/, "_")
      end

      def empty_state
        {
          "version" => SCHEMA_VERSION,
          "listener_id" => @listener_id,
          "updated_at" => nil,
          "channels" => {},
          "stale_skips" => {},
          "health" => {}
        }
      end

      def load_state
        return unless ::File.exist?(@path)

        raw = ::File.read(@path)
        parsed = JSON.parse(raw)
        unless parsed.is_a?(Hash)
          raise JSON::ParserError, "checkpoint root must be a JSON object"
        end

        @state = empty_state
        @state["updated_at"] = parsed["updated_at"]
        @state["channels"] = parsed["channels"] if parsed["channels"].is_a?(Hash)
        @state["stale_skips"] = parsed["stale_skips"] if parsed["stale_skips"].is_a?(Hash)
        @state["health"] = parsed["health"] if parsed["health"].is_a?(Hash)
      rescue StandardError => e
        Log.error("[Mattermost::CheckpointStore #{@listener_id}] failed to load #{@path}: #{e.class}: #{e.message}; starting empty")
        @on_load_error&.call(e)
        @state = empty_state
      end

      def persist_locked
        FileUtils.mkdir_p(@state_dir)
        tmp_path = ::File.join(
          @state_dir,
          ".#{::File.basename(@path)}.tmp.#{Process.pid}.#{Thread.current.object_id}.#{SecureRandom.hex(4)}"
        )
        content = JSON.pretty_generate(@state)

        ::File.open(tmp_path, ::File::WRONLY | ::File::CREAT | ::File::TRUNC, 0o644) do |f|
          f.write(content)
          f.flush
          f.fsync
        end
        ::File.rename(tmp_path, @path)
      rescue StandardError
        ::File.unlink(tmp_path) if tmp_path && ::File.exist?(tmp_path)
        raise
      end
    end
  end
end
