# frozen_string_literal: true

require "net/http"
require "json"
require "uri"
require "securerandom"

module AgentDaemon
  module Transport
    # Delivers via the Mattermost (Loop) bot REST API using one bot token.
    # Resolves human-readable channel names and usernames to ids, caching each
    # resolution for the lifetime of the daemon (ids are stable). Routes by
    # precedence: `channel_id` (posted verbatim, skipping name resolution) →
    # `user` (DM) → `channel` (named channel) → `default_channel`. An optional
    # `root_id` threads the post as a reply. stdlib only — Net::HTTP + json + uri.
    class Mattermost < Base
      def initialize(messenger_config)
        super
        @base_url = URI(messenger_config.fetch("base_url"))
        @token = messenger_config.fetch("token")
        @team = messenger_config.fetch("team")
        @default_channel = messenger_config.fetch("default_channel")
        @cache = {}
      end

      def deliver(message_data)
        message = message_data["message"]
        unless message.is_a?(String) && !message.strip.empty?
          raise PermanentMessageError, "message must be a nonblank String"
        end

        explicit_id = presence(message_data["channel_id"])
        channel = presence(message_data["channel"])
        user = presence(message_data["user"])
        root_id = presence(message_data["root_id"])

        if channel && user
          raise "message specifies both channel (#{channel.inspect}) and user (#{user.inspect}); refusing to guess a destination"
        end

        channel_id =
          if explicit_id
            explicit_id
          elsif user
            dm_channel_id(user)
          elsif channel
            channel_id_by_name(channel)
          else
            channel_id_by_name(@default_channel)
          end

        if message.length <= max_post_size
          create_post(channel_id, root_id, message)
        else
          file_id = upload_reply(channel_id, message)
          create_post(channel_id, root_id, "Полный ответ — в приложенном файле.", file_ids: [file_id])
        end
      end

      private

      def create_post(channel_id, root_id, message, file_ids: nil)
        body = { channel_id: channel_id, message: message }
        body[:root_id] = root_id if root_id
        body[:file_ids] = file_ids if file_ids
        post("/api/v4/posts", body)
      end

      def max_post_size
        @cache[:max_post_size] ||= begin
          limit = Integer(get("/api/v4/config/client?format=old").fetch("MaxPostSize"), 10)
          raise "Mattermost MaxPostSize is not positive: #{limit}" unless limit.positive?

          limit
        end
      end

      def upload_reply(channel_id, message)
        boundary = "AgentDaemon-#{SecureRandom.hex(16)}"
        req = Net::HTTP::Post.new("/api/v4/files")
        req["Content-Type"] = "multipart/form-data; boundary=#{boundary}"
        req.body = multipart_body(channel_id, boundary, message.b)

        parsed = request(req)
        info = parsed.is_a?(Hash) && parsed["file_infos"].is_a?(Array) ? parsed["file_infos"].first : nil
        file_id = info.is_a?(Hash) ? info["id"] : nil
        unless file_id.is_a?(String) && !file_id.strip.empty?
          raise "Mattermost file upload returned no usable file id"
        end

        file_id
      end

      # Keep multipart binary to preserve the original UTF-8 bytes.
      def multipart_body(channel_id, boundary, bytes)
        body = String.new(encoding: Encoding::BINARY)
        body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"channel_id\"\r\n\r\n#{channel_id}\r\n".b
        body << "--#{boundary}\r\nContent-Disposition: form-data; name=\"files\"; filename=\"reply.md\"\r\n" \
                "Content-Type: text/markdown;charset=utf-8\r\n\r\n".b
        body << bytes
        body << "\r\n--#{boundary}--\r\n".b
      end

      def bot_id
        @cache[:bot_id] ||= get("/api/v4/users/me").fetch("id")
      end

      def team_id
        @cache[:team_id] ||= get("/api/v4/teams/name/#{escape(@team)}").fetch("id")
      end

      def channel_id_by_name(name)
        (@cache[:channels] ||= {})[name] ||=
          get("/api/v4/teams/#{team_id}/channels/name/#{escape(name)}").fetch("id")
      end

      def dm_channel_id(username)
        (@cache[:dms] ||= {})[username] ||= begin
          user_id = get("/api/v4/users/username/#{escape(username)}").fetch("id")
          post("/api/v4/channels/direct", [bot_id, user_id]).fetch("id")
        end
      end

      def presence(value)
        value if value.is_a?(String) && !value.strip.empty?
      end

      def escape(segment)
        URI.encode_www_form_component(segment)
      end

      def get(path)
        request(Net::HTTP::Get.new(path))
      end

      def post(path, body)
        req = Net::HTTP::Post.new(path)
        req["Content-Type"] = "application/json"
        req.body = body.to_json
        request(req)
      end

      def request(req)
        req["Authorization"] = "Bearer #{@token}"

        response = http.request(req)

        unless response.is_a?(Net::HTTPSuccess)
          error = "Mattermost #{req.method} #{req.path} returned #{response.code}: #{response.body}"
          if response.code == "400" && req.is_a?(Net::HTTP::Post) && ["/api/v4/files", "/api/v4/posts"].include?(req.path)
            raise PermanentMessageError, error
          end

          raise error
        end

        body = response.body.to_s
        body.empty? ? {} : JSON.parse(body)
      end

      def http
        @http ||= begin
          h = Net::HTTP.new(@base_url.host, @base_url.port)
          h.use_ssl = @base_url.scheme == "https"
          h.open_timeout = 10
          h.read_timeout = 10
          h
        end
      end
    end
  end
end
