# frozen_string_literal: true

require "test_helper"
require "json"

class TestTransportMattermost < Minitest::Test
  CONFIG = {
    "type" => "mattermost",
    "base_url" => "https://mm.example.com",
    "token" => "secret-token",
    "team" => "eng",
    "default_channel" => "ops"
  }.freeze

  def fake(body)
    FakeSuccess.new(JSON.generate(body))
  end

  # Resolves the documented endpoints to stable fake ids.
  def handler
    lambda do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/users/me"] then fake(id: "bot1")
      when ["GET", "/api/v4/teams/name/eng"] then fake(id: "team1")
      when ["GET", "/api/v4/teams/team1/channels/name/dev-alerts"] then fake(id: "chan1")
      when ["GET", "/api/v4/teams/team1/channels/name/ops"] then fake(id: "chanOps")
      when ["GET", "/api/v4/users/username/ivan.petrov"] then fake(id: "user1")
      when ["POST", "/api/v4/channels/direct"] then fake(id: "dm1")
      when ["GET", "/api/v4/config/client?format=old"] then fake("MaxPostSize" => "16383")
      when ["POST", "/api/v4/posts"] then fake(id: "post1")
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
  end

  def with_transport(http)
    transport = AgentDaemon::Transport::Mattermost.new(CONFIG)
    stub_net_http(http) { yield transport, http }
  end

  def posts(http)
    http.requests.select { |r| r.path == "/api/v4/posts" }
  end

  # Answers the client-config GET and posts only; any name/user resolution
  # request is an assertion failure.
  def posts_only_http
    FakeHttp.new do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/config/client?format=old"] then fake("MaxPostSize" => "16383")
      when ["POST", "/api/v4/posts"] then fake(id: "post1")
      else raise "unexpected resolution request: #{req.method} #{req.path}"
      end
    end
  end

  # Config/posts/files endpoints with an overridable limit and upload/post responses.
  def delivery_http(limit: "16383", upload: nil, post: nil)
    FakeHttp.new do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/config/client?format=old"] then fake("MaxPostSize" => limit)
      when ["POST", "/api/v4/files"] then upload ? upload.call(req) : fake("file_infos" => [{ "id" => "file1" }])
      when ["POST", "/api/v4/posts"] then post ? post.call(req) : fake(id: "post1")
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
  end

  def uploads(http)
    http.requests.select { |r| r.path == "/api/v4/files" }
  end

  def test_posts_to_named_channel
    with_transport(FakeHttp.new(&handler)) do |t, http|
      t.deliver("channel" => "dev-alerts", "message" => "Build green")

      assert_equal 1, posts(http).size
      assert_equal({ "channel_id" => "chan1", "message" => "Build green" }, JSON.parse(posts(http).first.body))
      assert_equal "Bearer secret-token", posts(http).first["Authorization"]
    end
  end

  def test_direct_message_to_user
    with_transport(FakeHttp.new(&handler)) do |t, http|
      t.deliver("user" => "ivan.petrov", "message" => "hi")

      direct = http.requests.find { |r| r.path == "/api/v4/channels/direct" }
      assert_equal %w[bot1 user1], JSON.parse(direct.body)
      assert_equal({ "channel_id" => "dm1", "message" => "hi" }, JSON.parse(posts(http).first.body))
    end
  end

  def test_default_channel_fallback
    with_transport(FakeHttp.new(&handler)) do |t, http|
      t.deliver("message" => "SYSTEM:tracker boom")

      assert_equal({ "channel_id" => "chanOps", "message" => "SYSTEM:tracker boom" }, JSON.parse(posts(http).first.body))
    end
  end

  def test_both_channel_and_user_raises
    with_transport(FakeHttp.new(&handler)) do |t, http|
      err = assert_raises(RuntimeError) do
        t.deliver("channel" => "dev-alerts", "user" => "ivan.petrov", "message" => "x")
      end
      assert_includes err.message, "both"
      assert_empty posts(http)
    end
  end

  def test_channel_resolution_cached_across_deliveries
    with_transport(FakeHttp.new(&handler)) do |t, http|
      t.deliver("channel" => "dev-alerts", "message" => "one")
      t.deliver("channel" => "dev-alerts", "message" => "two")

      channel_lookups = http.requests.count { |r| r.path == "/api/v4/teams/team1/channels/name/dev-alerts" }
      team_lookups = http.requests.count { |r| r.path == "/api/v4/teams/name/eng" }
      assert_equal 1, channel_lookups
      assert_equal 1, team_lookups
      assert_equal 2, posts(http).size
    end
  end

  def test_resolution_failure_raises
    failing = FakeHttp.new do |req|
      req.path == "/api/v4/posts" ? fake(id: "post1") : FakeServerError.new
    end
    with_transport(failing) do |t, _http|
      err = assert_raises(RuntimeError) { t.deliver("channel" => "dev-alerts", "message" => "x") }
      assert_includes err.message, "503"
    end
  end

  def test_channel_id_used_verbatim_without_resolution
    with_transport(posts_only_http) do |t, http|
      t.deliver("channel_id" => "chanXYZ", "message" => "in thread")

      assert_equal [["GET", "/api/v4/config/client?format=old"], ["POST", "/api/v4/posts"]],
                   http.requests.map { |r| [r.method, r.path] }
      assert_equal({ "channel_id" => "chanXYZ", "message" => "in thread" }, JSON.parse(posts(http).first.body))
    end
  end

  def test_channel_id_takes_precedence_over_channel_name
    with_transport(posts_only_http) do |t, http|
      t.deliver("channel_id" => "chanXYZ", "channel" => "dev-alerts", "message" => "in thread")

      assert_equal [["GET", "/api/v4/config/client?format=old"], ["POST", "/api/v4/posts"]],
                   http.requests.map { |r| [r.method, r.path] }
      assert_equal({ "channel_id" => "chanXYZ", "message" => "in thread" }, JSON.parse(posts(http).first.body))
    end
  end

  def test_root_id_included_in_post_body
    with_transport(posts_only_http) do |t, http|
      t.deliver("channel_id" => "chanXYZ", "root_id" => "root123", "message" => "reply")

      assert_equal(
        { "channel_id" => "chanXYZ", "root_id" => "root123", "message" => "reply" },
        JSON.parse(posts(http).first.body)
      )
    end
  end

  def test_root_id_omitted_when_absent
    with_transport(FakeHttp.new(&handler)) do |t, http|
      t.deliver("channel" => "dev-alerts", "message" => "Build green")

      refute_includes JSON.parse(posts(http).first.body).keys, "root_id"
    end
  end

  def test_message_at_exact_unicode_limit_is_posted_verbatim
    message = "я" * 16_383
    with_transport(delivery_http) do |t, http|
      t.deliver("channel_id" => "chan1", "message" => message)

      assert_empty uploads(http)
      assert_equal 1, posts(http).size
      assert_equal message, JSON.parse(posts(http).first.body)["message"]
    end
  end

  def test_limit_counts_unicode_characters_not_bytes
    message = "я🎉я🎉я"
    with_transport(delivery_http(limit: "5")) do |t, http|
      t.deliver("channel_id" => "chan1", "message" => message)

      assert_empty uploads(http)
      assert_equal message, JSON.parse(posts(http).first.body)["message"]
    end
  end

  def test_one_char_over_limit_uploads_attachment
    with_transport(delivery_http(limit: "5")) do |t, http|
      t.deliver("channel_id" => "chan1", "message" => "я🎉я🎉я!")

      assert_equal 1, uploads(http).size
      assert_equal 1, posts(http).size
      assert_equal "Полный ответ — в приложенном файле.", JSON.parse(posts(http).first.body)["message"]
    end
  end

  def test_over_limit_uploads_full_attachment_then_posts_single_notice
    message = "Привет 🎉 " * 2000
    with_transport(delivery_http) do |t, http|
      t.deliver("channel_id" => "chanXYZ", "root_id" => "root123", "message" => message)

      assert_equal [["GET", "/api/v4/config/client?format=old"],
                    ["POST", "/api/v4/files"],
                    ["POST", "/api/v4/posts"]],
                   http.requests.map { |r| [r.method, r.path] }

      upload = uploads(http).first
      assert_equal "Bearer secret-token", upload["Authorization"]
      assert_match %r{\Amultipart/form-data; boundary=.+\z}, upload["Content-Type"]
      boundary = upload["Content-Type"][/boundary=(.+)\z/, 1]

      body = upload.body
      assert_equal Encoding::BINARY, body.encoding
      assert_includes body, "--#{boundary}\r\nContent-Disposition: form-data; name=\"channel_id\"\r\n\r\nchanXYZ\r\n"
      file_header = "--#{boundary}\r\nContent-Disposition: form-data; name=\"files\"; filename=\"reply.md\"\r\n" \
                    "Content-Type: text/markdown;charset=utf-8\r\n\r\n"
      assert_includes body, file_header
      payload = body.split(file_header, 2)[1]
      assert_equal message.b, payload.delete_suffix("\r\n--#{boundary}--\r\n")

      assert_equal(
        { "channel_id" => "chanXYZ", "root_id" => "root123",
          "message" => "Полный ответ — в приложенном файле.", "file_ids" => ["file1"] },
        JSON.parse(posts(http).first.body)
      )
    end
  end

  def test_config_limit_cached_across_deliveries
    with_transport(delivery_http) do |t, http|
      t.deliver("channel_id" => "chan1", "message" => "one")
      t.deliver("channel_id" => "chan1", "message" => "two")

      assert_equal 1, http.requests.count { |r| r.path == "/api/v4/config/client?format=old" }
      assert_equal 2, posts(http).size
    end
  end

  def test_bad_config_limit_is_transient
    [{ "MaxPostSize" => "abc" }, { "MaxPostSize" => "0" }, { "MaxPostSize" => "-3" }, {}].each do |config_body|
      http = FakeHttp.new do |req|
        case req.path
        when "/api/v4/config/client?format=old" then fake(config_body)
        when "/api/v4/posts" then fake(id: "post1")
        else raise "unexpected request: #{req.method} #{req.path}"
        end
      end
      with_transport(http) do |t, _|
        err = assert_raises(StandardError) { t.deliver("channel_id" => "chan1", "message" => "x") }
        refute_kind_of AgentDaemon::Transport::PermanentMessageError, err
        assert_empty posts(http)
      end
    end
  end

  def test_failed_config_limit_is_not_cached
    responses = [fake("MaxPostSize" => "abc"), fake("MaxPostSize" => "16383")]
    http = FakeHttp.new do |req|
      case req.path
      when "/api/v4/config/client?format=old" then responses.shift
      when "/api/v4/posts" then fake(id: "post1")
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
    with_transport(http) do |t, _|
      assert_raises(StandardError) { t.deliver("channel_id" => "chan1", "message" => "x") }
      t.deliver("channel_id" => "chan1", "message" => "x")

      assert_equal 1, posts(http).size
    end
  end

  def test_config_http_errors_are_transient
    [FakeClientError.new, FakeServerError.new].each do |failure|
      http = FakeHttp.new do |req|
        req.path == "/api/v4/config/client?format=old" ? failure : fake(id: "post1")
      end
      with_transport(http) do |t, _|
        err = assert_raises(StandardError) { t.deliver("channel_id" => "chan1", "message" => "x") }
        refute_kind_of AgentDaemon::Transport::PermanentMessageError, err
        assert_empty posts(http)
      end
    end
  end

  def test_upload_400_is_permanent_and_skips_post
    http = delivery_http(upload: ->(_req) { FakeClientError.new })
    with_transport(http) do |t, _|
      assert_raises(AgentDaemon::Transport::PermanentMessageError) do
        t.deliver("channel_id" => "chan1", "message" => "x" * 16_384)
      end
      assert_empty posts(http)
    end
  end

  def test_upload_without_usable_file_id_skips_post
    [{}, { "file_infos" => [] }, { "file_infos" => [{}] },
     { "file_infos" => [{ "id" => "" }] }, { "file_infos" => [{ "id" => 7 }] }].each do |upload_body|
      http = delivery_http(upload: ->(_req) { fake(upload_body) })
      with_transport(http) do |t, _|
        error = assert_raises(StandardError) { t.deliver("channel_id" => "chan1", "message" => "x" * 16_384) }
        assert_equal "Mattermost file upload returned no usable file id", error.message
        assert_empty posts(http)
      end
    end
  end

  def test_post_400_is_permanent_for_plain_and_attachment_posts
    http = delivery_http(post: ->(_req) { FakeClientError.new })
    with_transport(http) do |t, _|
      assert_raises(AgentDaemon::Transport::PermanentMessageError) do
        t.deliver("channel_id" => "chan1", "message" => "short")
      end
    end
    with_transport(http) do |t, _|
      assert_raises(AgentDaemon::Transport::PermanentMessageError) do
        t.deliver("channel_id" => "chan1", "message" => "x" * 16_384)
      end
    end
  end

  def test_post_auth_rate_and_server_errors_are_transient
    [FakeClientError.new("401"), FakeClientError.new("429"), FakeServerError.new].each do |failure|
      http = delivery_http(post: ->(_req) { failure })
      with_transport(http) do |t, _|
        err = assert_raises(RuntimeError) { t.deliver("channel_id" => "chan1", "message" => "x") }
        refute_kind_of AgentDaemon::Transport::PermanentMessageError, err
      end
    end
  end

  def test_network_errors_are_transient
    [Errno::ECONNREFUSED, Timeout::Error].each do |error_class|
      http = FakeHttp.new { |_req| raise error_class }
      with_transport(http) do |t, _|
        err = assert_raises(error_class) { t.deliver("channel_id" => "chan1", "message" => "x") }
        refute_kind_of AgentDaemon::Transport::PermanentMessageError, err
      end
    end
  end

  def test_direct_channel_creation_400_is_transient
    http = FakeHttp.new do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/users/me"] then fake(id: "bot1")
      when ["GET", "/api/v4/users/username/ivan.petrov"] then fake(id: "user1")
      when ["POST", "/api/v4/channels/direct"] then FakeClientError.new
      when ["GET", "/api/v4/config/client?format=old"] then fake("MaxPostSize" => "16383")
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
    with_transport(http) do |t, _|
      err = assert_raises(RuntimeError) { t.deliver("user" => "ivan.petrov", "message" => "hi") }
      refute_kind_of AgentDaemon::Transport::PermanentMessageError, err
    end
  end

  def test_invalid_message_is_permanent_without_any_request
    [nil, "", "   ", 42, { "a" => 1 }].each do |bad|
      with_transport(delivery_http) do |t, http|
        error = assert_raises(AgentDaemon::Transport::PermanentMessageError) do
          t.deliver("channel_id" => "chan1", "message" => bad)
        end
        assert_equal "message must be a nonblank String", error.message
        assert_empty http.requests
      end
    end
  end
end
