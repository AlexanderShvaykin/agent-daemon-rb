# frozen_string_literal: true

require "fileutils"
require "securerandom"
require "time"
require "yaml"

module AgentDaemon
  module Mattermost
    # Single synchronized, atomic work-item writer shared by WebSocket Listener
    # and REST Reconciler. Strictly deduplicates by `post_id` (never `root_id`)
    # using both a bounded in-memory seen set and on-disk checks ordered along
    # the file lifecycle (inbox -> done -> failed) so a concurrent move cannot
    # hide an existing item.
    class WorkItemStore
      DEFAULT_MAX_SEEN = 10_000

      def initialize(input_dir:, archive_dir:, failed_dir:, max_seen: DEFAULT_MAX_SEEN)
        @input_dir = input_dir
        @archive_dir = archive_dir
        @failed_dir = failed_dir
        @max_seen = max_seen
        @seen_post_ids = {}
        @mutex = Mutex.new
      end

      def already_seen?(post_id)
        return false unless valid_post_id?(post_id)

        @mutex.synchronize do
          seen_locked?(post_id)
        end
      end

      # Atomically publishes `<input_dir>/<post_id>.yml` if no item for this
      # post_id has been seen in memory or on disk.
      # Returns :created or :duplicate. Raises on invalid post_id or I/O error.
      def create_if_absent(post_id:, message:, channel_id:, root_id:, sender:, channel_name:,
                           source: "websocket", created_at: Time.now.utc.iso8601)
        raise ArgumentError, "post_id must be a non-empty String" unless valid_post_id?(post_id)

        @mutex.synchronize do
          return :duplicate if seen_locked?(post_id)

          normalized_root_id = root_id.nil? || root_id.empty? ? post_id : root_id
          item = {
            "message" => message,
            "channel_id" => channel_id,
            "root_id" => normalized_root_id,
            "sender" => sender,
            "channel_name" => channel_name,
            "post_id" => post_id,
            "created_at" => created_at,
            "source" => source.to_s
          }

          write_atomic(post_id, YAML.dump(item))
          remember_locked(post_id)
          :created
        end
      end

      private

      def valid_post_id?(post_id)
        post_id.is_a?(String) && !post_id.empty?
      end

      def seen_locked?(post_id)
        return true if @seen_post_ids.key?(post_id)
        return false unless exists_on_disk?(post_id)

        remember_locked(post_id)
        true
      end

      # Checked in exact forward lifecycle order (inbox -> done -> failed) so
      # a consumer moving a file while we scan cannot slip it behind our check.
      def exists_on_disk?(post_id)
        name = "#{post_id}.yml"
        [@input_dir, @archive_dir, @failed_dir].any? { |dir| ::File.exist?(::File.join(dir, name)) }
      end

      def remember_locked(post_id)
        @seen_post_ids[post_id] = true
        while @seen_post_ids.size > @max_seen
          @seen_post_ids.shift
        end
      end

      def write_atomic(post_id, content)
        FileUtils.mkdir_p(@input_dir)
        target_path = ::File.join(@input_dir, "#{post_id}.yml")
        # Starts with '.' and ends with '.tmp...' so Runner::File's *.yml glob
        # never observes a partially written file.
        tmp_path = ::File.join(
          @input_dir,
          ".#{post_id}.yml.tmp.#{Process.pid}.#{Thread.current.object_id}.#{SecureRandom.hex(4)}"
        )

        ::File.open(tmp_path, ::File::WRONLY | ::File::CREAT | ::File::TRUNC, 0o644) do |f|
          f.write(content)
          f.flush
          f.fsync
        end
        ::File.rename(tmp_path, target_path)
      rescue StandardError
        ::File.unlink(tmp_path) if tmp_path && ::File.exist?(tmp_path)
        raise
      end
    end
  end
end
