# frozen_string_literal: true

require "test_helper"
require "json"
require "tmpdir"
require "fileutils"
require "time"

class TestMattermostListener < Minitest::Test
  BOT_ID = "bot1"

  def setup
    @dir = Dir.mktmpdir("mm-listener")
    @input_dir   = ::File.join(@dir, "inbox")
    @archive_dir = ::File.join(@dir, "done")
    @failed_dir  = ::File.join(@dir, "failed")
    [@input_dir, @archive_dir, @failed_dir].each { |d| FileUtils.mkdir_p(d) }

    AgentDaemon::Log.instance_variable_set(:@logger, ::Logger.new(::File::NULL))
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && ::File.directory?(@dir)
    AgentDaemon::Log.instance_variable_set(:@logger, nil)
  end

  def trigger_config(overrides = {})
    {
      "base_url" => "https://mm.example.com",
      "token" => "secret-token",
      "team" => "eng",
      "channels" => ["town-square"],
      "input_dir" => @input_dir,
      "archive_dir" => @archive_dir,
      "failed_dir" => @failed_dir
    }.merge(overrides)
  end

  def build_listener(overrides = {})
    AgentDaemon::Mattermost::Listener.new(trigger_config(overrides), AgentDaemon::ShutdownFlag.new)
  end

  TEAM_ID = "team1"

  # Resolves bot id via GET /api/v4/users/me and team id via
  # GET /api/v4/teams/name/{team}, then runs the block.
  def prepared_listener(overrides = {})
    listener = build_listener(overrides)
    http = FakeHttp.new do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/users/me"] then FakeSuccess.new(JSON.generate(id: BOT_ID))
      when ["GET", "/api/v4/teams/name/eng"] then FakeSuccess.new(JSON.generate(id: TEAM_ID))
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
    stub_net_http(http) { listener.prepare }
    yield listener, http if block_given?
    listener
  end

  # Builds a `posted` event frame matching the Mattermost wire format: data.post
  # and data.mentions are themselves JSON-encoded strings.
  def posted_frame(post: {}, mentions: [BOT_ID], channel_name: "town-square", channel_type: "O", sender_name: "@alice", team_id: "team1", include_mentions: true)
    post_obj = {
      "id" => "POSTID",
      "user_id" => "UID",
      "channel_id" => "CID",
      "message" => "@bot hi",
      "root_id" => "",
      "create_at" => 1_700_000_000_000
    }.merge(post)

    data = {
      "channel_name" => channel_name,
      "channel_display_name" => "Town Square",
      "channel_type" => channel_type,
      "sender_name" => sender_name,
      "team_id" => team_id,
      "post" => JSON.generate(post_obj)
    }
    data["mentions"] = JSON.generate(mentions) if include_mentions

    JSON.generate("event" => "posted", "seq" => 7, "data" => data, "broadcast" => {})
  end

  def item_path(post_id)
    ::File.join(@input_dir, "#{post_id}.yml")
  end

  def written_item(post_id)
    YAML.safe_load(::File.read(item_path(post_id)))
  end

  def test_qualifying_mention_writes_work_item
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p100" }))

    assert ::File.exist?(item_path("p100")), "expected p100.yml to be written"
    item = written_item("p100")
    assert_equal "@bot hi", item["message"]
    assert_equal "CID", item["channel_id"]
    assert_equal "@alice", item["sender"]
    assert_equal "town-square", item["channel_name"]
    assert_equal "p100", item["post_id"]
    assert item.key?("created_at")
    assert Time.iso8601(item["created_at"]), "created_at must be parseable ISO-8601"
  end

  def test_threaded_mention_keeps_existing_root
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p200", "root_id" => "ROOT9" }))

    assert_equal "ROOT9", written_item("p200")["root_id"]
  end

  def test_unthreaded_mention_opens_thread_on_itself
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p300", "root_id" => "" }))

    assert_equal "p300", written_item("p300")["root_id"]
  end

  def test_self_authored_post_ignored
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p400", "user_id" => BOT_ID }))

    refute ::File.exist?(item_path("p400")), "self-authored post must not write a work-item"
  end

  def test_non_allowlisted_channel_ignored
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p500" }, channel_name: "random"))

    refute ::File.exist?(item_path("p500")), "non-allowlisted channel must be ignored"
  end

  def test_allowlisted_channel_in_other_team_ignored
    listener = prepared_listener
    # Same channel name, different team — the allowlist is scoped to the
    # configured team, so a like-named channel elsewhere must not trigger.
    listener.on_message(posted_frame(post: { "id" => "p550" }, team_id: "other-team"))

    refute ::File.exist?(item_path("p550")), "mention in a same-named channel of another team must be ignored"
  end

  def test_bot_not_mentioned_ignored
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p600" }, mentions: ["someone-else"]))

    refute ::File.exist?(item_path("p600")), "must not write when bot not mentioned"
  end

  def test_absent_mentions_ignored
    listener = prepared_listener
    listener.on_message(posted_frame(post: { "id" => "p650" }, include_mentions: false))

    refute ::File.exist?(item_path("p650")), "absent mentions key means no mention"
  end

  def test_allowlisted_direct_message_without_mention_writes_work_item
    listener = prepared_listener("direct_users" => ["alexander.shvaykin"])

    listener.on_message(posted_frame(
      post: { "id" => "dm100" },
      channel_type: "D",
      channel_name: "unrelated",
      sender_name: "@alexander.shvaykin",
      team_id: "other-team",
      include_mentions: false
    ))

    assert ::File.exist?(item_path("dm100")), "allowlisted direct message must not require a mention"
  end

  def test_direct_message_from_non_allowlisted_user_is_ignored
    listener = prepared_listener("direct_users" => ["alexander.shvaykin"])

    listener.on_message(posted_frame(
      post: { "id" => "dm200" },
      channel_type: "D",
      sender_name: "mallory",
      include_mentions: false
    ))

    refute ::File.exist?(item_path("dm200")), "non-allowlisted direct message must be ignored"
  end

  def test_direct_users_do_not_bypass_non_direct_message_mention_filter
    listener = prepared_listener("direct_users" => ["alexander.shvaykin"])

    listener.on_message(posted_frame(
      post: { "id" => "p675" },
      sender_name: "alexander.shvaykin",
      include_mentions: false
    ))

    refute ::File.exist?(item_path("p675")), "non-direct messages must still mention the bot"
  end

  def test_dedup_against_inbox
    listener = prepared_listener
    ::File.write(item_path("p700"), "existing: true\n")

    listener.on_message(posted_frame(post: { "id" => "p700" }))

    assert_equal "existing: true\n", ::File.read(item_path("p700")), "must not overwrite inbox item"
  end

  def test_dedup_against_archive
    listener = prepared_listener
    ::File.write(::File.join(@archive_dir, "p800.yml"), "done\n")

    listener.on_message(posted_frame(post: { "id" => "p800" }))

    refute ::File.exist?(item_path("p800")), "must not re-enqueue an already-archived mention"
  end

  def test_dedup_against_failed
    listener = prepared_listener
    ::File.write(::File.join(@failed_dir, "p900.yml"), "failed\n")

    listener.on_message(posted_frame(post: { "id" => "p900" }))

    refute ::File.exist?(item_path("p900")), "must not re-enqueue a failed mention"
  end

  def test_on_message_routes_non_posted_event_ignored
    listener = prepared_listener
    frame = JSON.generate("event" => "post_edited", "seq" => 8, "data" => {})

    listener.on_message(frame)

    assert_empty Dir.glob(::File.join(@input_dir, "*.yml")), "non-posted events write nothing"
  end

  def test_hello_event_resets_backoff_without_writing
    listener = prepared_listener
    # Simulate a grown reconnect backoff after prior failures (white-box).
    listener.instance_variable_set(:@backoff, 16)

    listener.on_message(JSON.generate("event" => "hello", "seq" => 1, "data" => { "server_version" => "9.0.0" }))

    assert_equal AgentDaemon::Mattermost::Listener::INITIAL_BACKOFF, listener.backoff,
                 "hello must reset the reconnect backoff to the initial value"
    assert_empty Dir.glob(::File.join(@input_dir, "*.yml")), "hello must not write a work-item"
  end

  def test_malformed_frame_ignored
    listener = prepared_listener

    # Must not raise.
    listener.on_message("this is not json {")
    listener.on_message("")

    assert_empty Dir.glob(::File.join(@input_dir, "*.yml")), "malformed frames write nothing"
  end

  def test_handle_event_directly_callable
    listener = prepared_listener
    event = JSON.parse(posted_frame(post: { "id" => "p1000" }))

    listener.handle_event(event)

    assert ::File.exist?(item_path("p1000")), "handle_event should write a qualifying work-item"
  end

  def test_prepare_resolves_bot_id_and_team_id
    http = FakeHttp.new do |req|
      case [req.method, req.path]
      when ["GET", "/api/v4/users/me"] then FakeSuccess.new(JSON.generate(id: BOT_ID))
      when ["GET", "/api/v4/teams/name/eng"] then FakeSuccess.new(JSON.generate(id: TEAM_ID))
      else raise "unexpected request: #{req.method} #{req.path}"
      end
    end
    listener = build_listener
    stub_net_http(http) { listener.prepare }

    assert_equal BOT_ID, listener.bot_id
    assert_equal TEAM_ID, listener.team_id
    assert_equal(
      [["GET", "/api/v4/users/me", "Bearer secret-token"],
       ["GET", "/api/v4/teams/name/eng", "Bearer secret-token"]],
      http.requests.map { |req| [req.method, req.path, req["Authorization"]] }
    )
  end

  def test_write_creates_missing_input_dir
    listener = prepared_listener
    FileUtils.remove_entry(@input_dir)

    listener.on_message(posted_frame(post: { "id" => "p1100" }))

    assert ::File.exist?(item_path("p1100")), "listener must create the inbox dir before writing"
  end

  # ---- WebSocket heartbeat, auth timeout, single-flight reconnect, metrics ----

  class FakeWebSocket
    attr_reader :sent, :pings, :closed

    def initialize
      @handlers = Hash.new { |h, k| h[k] = [] }
      @sent = []
      @pings = []
      @closed = 0
    end

    def on(event, &block)
      @handlers[event] << block
    end

    def emit(event, payload = nil)
      @handlers[event].each { |h| h.call(payload) }
    end

    def send(data)
      @sent << data
    end

    def ping(message = "", &callback)
      @pings << [message, callback]
    end

    def close
      @closed += 1
    end
  end

  class FakeReconciler
    attr_reader :triggers

    def initialize
      @triggers = []
    end

    def trigger(reason)
      @triggers << reason
    end
  end

  def test_heartbeat_timeout_forces_reconnect_and_ignores_stale_close
    now = 100.0
    events = []
    sockets = []
    scheduled = []
    listener = AgentDaemon::Mattermost::Listener.new(
      trigger_config("heartbeat" => { "interval_seconds" => 30, "timeout_seconds" => 90, "auth_timeout_seconds" => 15 }),
      AgentDaemon::ShutdownFlag.new,
      listener_id: "wf:hb",
      on_event: ->(ev) { events << ev },
      clock: -> { now }
    )
    listener.define_singleton_method(:build_client) do
      ws = FakeWebSocket.new
      sockets << ws
      ws
    end
    listener.define_singleton_method(:schedule_once) do |delay, &block|
      token = [:once, delay, block]
      scheduled << token
      token
    end
    listener.define_singleton_method(:schedule_periodic) { |_interval, &block| [:periodic, block] }
    listener.define_singleton_method(:cancel_timer_safely) { |_timer| nil }

    listener.send(:connect_websocket)
    ws1 = sockets.first
    ws1.emit(:open)
    listener.on_message(JSON.generate("event" => "hello", "seq" => 1, "data" => {}))
    assert_equal :connected, listener.ws_state

    # Simulate pong arriving at t=140s — keeps connection healthy at t=190s.
    now = 140.0
    listener.send(:send_ping)
    assert_equal 1, ws1.pings.size
    ws1.pings.last.last.call
    assert listener.metrics_snapshot["last_pong_at"]

    now = 190.0
    listener.send(:check_heartbeat_timeout)
    assert_equal :connected, listener.ws_state
    assert_equal 0, ws1.closed

    # Silence for >= 90s forces close and schedules reconnect.
    now = 235.0
    listener.send(:check_heartbeat_timeout)
    assert_equal 1, ws1.closed
    assert_equal :reconnecting, listener.ws_state
    assert_equal 1, listener.metrics_snapshot["reconnect_count"]
    assert_equal 1, scheduled.count { |t| t[0] == :once && t[1] == 1 }
    assert(events.any? { |ev| ev["event"] == "mattermost.ws.heartbeat_timeout" })

    # Delayed :close from the dead socket must be ignored (no second reconnect).
    ws1.emit(:close)
    assert_equal 1, listener.metrics_snapshot["reconnect_count"]
    assert_equal 1, scheduled.count { |t| t[0] == :once && t[1] == 1 }
  end

  def test_auth_timeout_forces_reconnect_and_reconnect_triggers_reconciler
    now = 10.0
    sockets = []
    scheduled = []
    events = []
    reconciler = FakeReconciler.new
    listener = AgentDaemon::Mattermost::Listener.new(
      trigger_config("heartbeat" => { "interval_seconds" => 30, "timeout_seconds" => 90, "auth_timeout_seconds" => 15 }),
      AgentDaemon::ShutdownFlag.new,
      listener_id: "wf:auth",
      on_event: ->(ev) { events << ev },
      clock: -> { now }
    )
    listener.instance_variable_set(:@reconciler, reconciler)
    listener.define_singleton_method(:build_client) do
      ws = FakeWebSocket.new
      sockets << ws
      ws
    end
    listener.define_singleton_method(:schedule_once) do |delay, &block|
      token = [:once, delay, block]
      scheduled << token
      token
    end
    listener.define_singleton_method(:schedule_periodic) { |_interval, &block| [:periodic, block] }
    listener.define_singleton_method(:cancel_timer_safely) { |_timer| nil }

    listener.send(:connect_websocket)
    ws1 = sockets.first
    ws1.emit(:open)
    assert_equal :authenticating, listener.ws_state
    assert_equal 1, scheduled.size

    # Fire auth timeout before hello arrives.
    scheduled.pop[2].call
    assert_equal 1, ws1.closed
    assert_equal :reconnecting, listener.ws_state
    assert_equal 1, listener.metrics_snapshot["reconnect_count"]
    assert(events.any? { |ev| ev["event"] == "mattermost.ws.auth_timeout" })

    # Fire reconnect timer, connect, authenticate twice -> second hello triggers reconciler.
    scheduled.pop[2].call
    ws2 = sockets.last
    ws2.emit(:open)
    listener.on_message(JSON.generate("event" => "hello", "seq" => 1, "data" => {}))
    assert_equal [], reconciler.triggers

    listener.send(:force_reconnect!, "simulated drop")
    scheduled.pop[2].call
    ws3 = sockets.last
    ws3.emit(:open)
    listener.on_message(JSON.generate("event" => "hello", "seq" => 1, "data" => {}))
    assert_equal [:reconnect], reconciler.triggers
    assert_equal AgentDaemon::Mattermost::Listener::INITIAL_BACKOFF, listener.backoff
  end

  def test_single_flight_reconnect_prevents_duplicate_timers
    sockets = []
    scheduled = []
    listener = AgentDaemon::Mattermost::Listener.new(
      trigger_config,
      AgentDaemon::ShutdownFlag.new,
      listener_id: "wf:sf"
    )
    listener.define_singleton_method(:build_client) do
      ws = FakeWebSocket.new
      sockets << ws
      ws
    end
    listener.define_singleton_method(:schedule_once) do |delay, &block|
      token = [:once, delay, block]
      scheduled << token
      token
    end
    listener.define_singleton_method(:schedule_periodic) { |_interval, &block| [:periodic, block] }
    listener.define_singleton_method(:cancel_timer_safely) { |_timer| nil }

    listener.send(:connect_websocket)
    listener.send(:schedule_reconnect, "reason 1")
    listener.send(:schedule_reconnect, "reason 2")
    listener.send(:schedule_reconnect, "reason 3")

    assert_equal 1, scheduled.size
    assert_equal 1, listener.metrics_snapshot["reconnect_count"]
  end
end
