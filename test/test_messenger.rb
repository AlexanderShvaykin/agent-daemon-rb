# frozen_string_literal: true

require "test_helper"
require "stringio"
require "tmpdir"
require "yaml"
require "json"

class TestMessenger < Minitest::Test
  include LogStubbing

  class ConfigStub
    attr_reader :messenger, :message_dir

    def initialize(messenger, message_dir)
      @messenger = messenger
      @message_dir = message_dir
    end
  end

  class ShutdownStub
    def value
      false
    end
  end

  class TransportStub
    attr_reader :messages

    def initialize
      @messages = []
    end

    def deliver(message)
      @messages << message
    end
  end

  # Trips the generation cancel token on its first delivery, so a Messenger
  # holding a backlog has to observe the token *inside* the per-file loop to
  # stop. Without that, the only cancel-aware test writes zero files and never
  # enters the loop at all.
  class CancellingTransportStub < TransportStub
    def initialize(cancel_flag)
      super()
      @cancel_flag = cancel_flag
    end

    def deliver(message)
      super
      @cancel_flag.set!
    end
  end

  class RejectingTransportStub < TransportStub
    attr_reader :attempts

    def initialize(error_class, rejected_key)
      super()
      @error_class = error_class
      @rejected_key = rejected_key
      @attempts = []
    end

    def deliver(message)
      @attempts << message["task_key"]
      raise @error_class, "rejected by server" if message["task_key"] == @rejected_key

      super
    end
  end

  class StateSink
    attr_reader :records, :published

    def initialize
      @records = []
      @published = Thread::Queue.new
    end

    def publish(_entity_id, record)
      @records << record
      @published << record
    end
  end

  def setup
    @tmpdir = Dir.mktmpdir
    @message_dir = File.join(@tmpdir, "to_message")
    FileUtils.mkdir_p(@message_dir)

    # These tests exercise Messenger#run, which logs a line per delivery.
    # AgentDaemon::Log's logger is a process-wide singleton, so silence it for
    # the duration of this file and hand back whatever was installed before.
    stub_null_logger!
  end

  def teardown
    restore_logger!
    FileUtils.remove_entry(@tmpdir)
  end

  def process(messenger_config, payload)
    config = ConfigStub.new(messenger_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = TransportStub.new
    messenger.instance_variable_set(:@transport, transport)
    path = File.join(@message_dir, "message.yml")
    File.write(path, payload.to_yaml)
    messenger.send(:process_file, path)
    transport.messages.first
  end

  def mattermost_config(alerts = nil)
    {
      "type" => "mattermost",
      "base_url" => "https://mm.example.com",
      "token" => "token",
      "team" => "eng",
      "default_channel" => "ops",
      "interval" => 1
    }.tap { |config| config["alerts"] = alerts if alerts }
  end

  def test_iterate_processes_yml_and_yaml_in_global_filename_order
    files = {
      "post-2-result.yml" => "post-2-result.yml",
      "post-1-ack.yaml" => "post-1-ack.yaml",
      "reply.yml" => "reply.yml",
      "reply.yaml" => "reply.yaml"
    }
    files.each do |filename, task_key|
      File.write(
        File.join(@message_dir, filename),
        { "task_key" => task_key, "message" => task_key }.to_yaml
      )
    end
    ignored_path = File.join(@message_dir, "post-3.yaml.tmp")
    File.write(ignored_path, { "task_key" => "ignored" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = TransportStub.new
    messenger.instance_variable_set(:@transport, transport)

    messenger.send(:iterate)

    expected_order = files.keys.sort
    assert_equal expected_order, transport.messages.map { |message| message["task_key"] }
    assert_equal expected_order, Dir.children(File.join(@message_dir, "sent")).sort
    files.each_key { |filename| refute_path_exists File.join(@message_dir, filename) }
    assert_path_exists ignored_path
  end

  def test_malformed_yaml_is_quarantined_without_blocking_the_queue
    File.write(File.join(@message_dir, "broken.yml"), "message: |\n  first\n- broken\n")
    File.write(File.join(@message_dir, "valid.yml"), { "task_key" => "valid", "message" => "ok" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = TransportStub.new
    messenger.instance_variable_set(:@transport, transport)

    messenger.send(:iterate)

    assert_equal %w[valid], transport.messages.map { |message| message["task_key"] }
    assert_equal %w[broken.yml], Dir.children(File.join(@message_dir, "failed"))
    assert_equal %w[valid.yml], Dir.children(File.join(@message_dir, "sent"))
  end

  # An agent that decides it has nothing to add still has to leave a file: a
  # trigger with expects_message_file? set reads a missing one as a failed run
  # and retries it. So silence is stated, not implied — and archiving the file
  # acks the work item, because the decision is final rather than deferred.
  def test_a_skipped_message_is_archived_without_being_sent
    File.write(File.join(@message_dir, "quiet.yml"),
               { "task_key" => "quiet", "skip" => true, "reason" => "not addressed to me" }.to_yaml)
    File.write(File.join(@message_dir, "loud.yml"),
               { "task_key" => "loud", "message" => "答" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = TransportStub.new
    messenger.instance_variable_set(:@transport, transport)

    messenger.send(:iterate)

    assert_equal %w[loud], transport.messages.map { |m| m["task_key"] }
    assert_equal %w[loud.yml quiet.yml], Dir.children(File.join(@message_dir, "sent")).sort
  end

  # The point of logging a silence is being able to check it later, and nothing
  # obliges the agent to restate the work item in a file that carries no reply.
  def test_a_skip_without_a_task_key_is_logged_by_filename
    File.write(File.join(@message_dir, "01ABC.yml"),
               { "skip" => true, "reason" => "nobody addressed me" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    messenger.instance_variable_set(:@transport, TransportStub.new)

    log = capture_log { messenger.send(:iterate) }

    assert_match(/Skipping 01ABC\.yml: nobody addressed me/, log)
  end

  def test_permanent_delivery_error_quarantines_once_and_queue_continues
    File.write(File.join(@message_dir, "bad.yml"), { "task_key" => "bad", "message" => "too long" }.to_yaml)
    File.write(File.join(@message_dir, "valid.yml"), { "task_key" => "valid", "message" => "ok" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = RejectingTransportStub.new(AgentDaemon::Transport::PermanentMessageError, "bad")
    messenger.instance_variable_set(:@transport, transport)

    log = capture_log { messenger.send(:iterate) }

    assert_equal %w[bad valid], transport.attempts
    assert_equal %w[bad.yml], Dir.children(File.join(@message_dir, "failed"))
    assert_equal %w[valid.yml], Dir.children(File.join(@message_dir, "sent"))
    assert_match(/bad\.yml/, log)
    assert_match(/rejected by server/, log)
    assert_equal 0, messenger.instance_variable_get(:@consecutive_errors)

    messenger.send(:iterate)

    assert_equal %w[bad valid], transport.attempts, "quarantined file must not be retried"
  end

  def test_transient_delivery_error_keeps_message_queued
    File.write(File.join(@message_dir, "retry.yml"), { "task_key" => "retry", "message" => "ok" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)
    transport = RejectingTransportStub.new(RuntimeError, "retry")
    messenger.instance_variable_set(:@transport, transport)

    messenger.send(:iterate)
    messenger.send(:iterate)

    assert_equal %w[retry retry], transport.attempts
    assert_path_exists File.join(@message_dir, "retry.yml")
    refute_path_exists File.join(@message_dir, "failed")
    assert_equal 2, messenger.instance_variable_get(:@consecutive_errors)
  end

  def test_http_400_from_mattermost_quarantines_yaml_and_next_file_still_delivers
    http = FakeHttp.new do |req|
      case req.path
      when "/api/v4/config/client?format=old" then FakeSuccess.new(JSON.generate("MaxPostSize" => "16383"))
      when "/api/v4/posts"
        if JSON.parse(req.body)["message"] == "rejected"
          FakeClientError.new
        else
          FakeSuccess.new(JSON.generate(id: "post1"))
        end
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
    File.write(File.join(@message_dir, "bad.yml"),
               { "task_key" => "bad", "channel_id" => "chan1", "message" => "rejected" }.to_yaml)
    File.write(File.join(@message_dir, "valid.yml"),
               { "task_key" => "valid", "channel_id" => "chan1", "message" => "ok" }.to_yaml)

    config = ConfigStub.new(mattermost_config, @message_dir)
    messenger = AgentDaemon::Messenger.new(config, ShutdownStub.new)

    stub_net_http(http) do
      messenger.send(:iterate)
      messenger.send(:iterate)
    end

    assert_equal %w[bad.yml], Dir.children(File.join(@message_dir, "failed"))
    assert_equal %w[valid.yml], Dir.children(File.join(@message_dir, "sent"))
    posted = http.requests.select { |r| r.path == "/api/v4/posts" }.map { |r| JSON.parse(r.body)["message"] }
    assert_equal %w[rejected ok], posted, "quarantined message must not be posted again"
  end

  def test_routes_system_alert_to_configured_user_as_separate_post
    delivered = process(
      mattermost_config("user" => "alexander.shvaykin"),
      "system_alert" => true,
      "task_key" => "SYSTEM:reviewer",
      "channel_id" => "source-channel",
      "root_id" => "source-root",
      "message" => "Runner reviewer failed"
    )

    assert_equal "alexander.shvaykin", delivered["user"]
    refute delivered.key?("channel_id")
    refute delivered.key?("root_id")
    refute delivered.key?("channel")
  end

  def test_routes_system_alert_to_configured_channel
    delivered = process(
      mattermost_config("channel" => "dev-alerts"),
      "system_alert" => true,
      "task_key" => "SYSTEM:reviewer",
      "message" => "Runner reviewer failed"
    )

    assert_equal "dev-alerts", delivered["channel"]
    refute delivered.key?("user")
    refute delivered.key?("root_id")
  end

  def test_system_alert_without_alerts_keeps_default_channel_fallback
    delivered = process(
      mattermost_config,
      "system_alert" => true,
      "task_key" => "SYSTEM:reviewer",
      "message" => "Runner reviewer failed"
    )

    refute delivered.key?("channel")
    refute delivered.key?("user")
  end

  def test_generation_cancel_stops_the_messenger_without_publishing_stopped
    config = ConfigStub.new(mattermost_config.merge("interval" => 60), @message_dir)
    shutdown_flag = AgentDaemon::ShutdownFlag.new
    cancel_flag = AgentDaemon::ShutdownFlag.new
    state_sink = StateSink.new
    sinks = AgentDaemon::Sinks::Bundle.new(entity_id: "messenger:wf", state: state_sink)
    messenger = AgentDaemon::Messenger.new(
      config, shutdown_flag, sinks: sinks, cancel_flag: cancel_flag
    )

    thread = Thread.new { messenger.run }
    assert_equal({ status: :running }, state_sink.published.pop)
    cancel_flag.set!

    assert thread.join(2), "cancelled Messenger did not return within its existing tick bound"
    assert_equal [{ status: :running }], state_sink.records
  ensure
    shutdown_flag&.set!
    thread&.join(2)
  end

  # `iterate`'s per-file gate is `break if stopping?`, not `break if
  # @shutdown_flag.value`. Revert that one line and a manually restarted
  # Messenger drains its whole queue to the webhook before returning, which is
  # exactly the turnover window the restart is waiting on.
  def test_generation_cancel_stops_the_messenger_mid_backlog
    3.times do |i|
      File.write(File.join(@message_dir, "m#{i}.yml"), { "text" => "n#{i}" }.to_yaml)
    end
    config = ConfigStub.new(mattermost_config.merge("interval" => 60), @message_dir)
    shutdown_flag = AgentDaemon::ShutdownFlag.new
    cancel_flag = AgentDaemon::ShutdownFlag.new
    transport = CancellingTransportStub.new(cancel_flag)
    messenger = AgentDaemon::Messenger.new(config, shutdown_flag, cancel_flag: cancel_flag)
    messenger.instance_variable_set(:@transport, transport)

    thread = Thread.new { messenger.run }

    assert thread.join(2), "cancelled Messenger did not return within its existing tick bound"
    assert_equal 1, transport.messages.size,
                 "a cancelled Messenger must stop mid-backlog, not drain the queue"
    assert_equal 2, Dir.glob(File.join(@message_dir, "*.yml")).size,
                 "the undelivered messages must stay in message_dir for the next generation"
  ensure
    shutdown_flag&.set!
    thread&.join(2)
  end
end
