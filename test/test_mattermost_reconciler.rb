# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "json"
require "yaml"
require "time"

class TestMattermostReconciler < Minitest::Test
  include LogStubbing

  BOT_ID = "bot1"
  TEAM_ID = "team1"
  CHANNEL_ID = "chan1"

  def setup
    stub_null_logger!
    @dir = Dir.mktmpdir("mm-reconciler")
    @input_dir = File.join(@dir, "inbox")
    @archive_dir = File.join(@dir, "done")
    @failed_dir = File.join(@dir, "failed")
    @state_dir = File.join(@dir, "state")
    [@input_dir, @archive_dir, @failed_dir, @state_dir].each { |d| FileUtils.mkdir_p(d) }

    @now = Time.utc(2026, 12, 25, 18, 0, 0)
    @events = []
    @shutdown = AgentDaemon::ShutdownFlag.new
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
    restore_logger!
  end

  def ms(time)
    (time.to_f * 1000).to_i
  end

  def build_env(overrides = {})
    trigger = {
      "base_url" => "https://mm.example.com",
      "token" => "bot-token",
      "team" => "eng",
      "channels" => ["agent-runs"],
      "input_dir" => @input_dir,
      "archive_dir" => @archive_dir,
      "failed_dir" => @failed_dir,
      "reconciliation" => {
        "enabled" => true,
        "interval_seconds" => 60,
        "overlap_seconds" => 60,
        "max_replay_age_seconds" => 1800,
        "state_dir" => @state_dir
      }
    }.merge(overrides)

    store = AgentDaemon::Mattermost::WorkItemStore.new(
      input_dir: @input_dir, archive_dir: @archive_dir, failed_dir: @failed_dir
    )
    listener_id = overrides.fetch(:listener_id, "wf:agent-runs")
    checkpoint = AgentDaemon::Mattermost::CheckpointStore.new(
      state_dir: @state_dir, listener_id: listener_id
    )
    metrics = AgentDaemon::Mattermost::Metrics.new(
      listener_id: listener_id, on_event: ->(ev) { @events << ev }
    )
    reconciler = AgentDaemon::Mattermost::Reconciler.new(
      trigger,
      @shutdown,
      work_item_store: store,
      checkpoint_store: checkpoint,
      metrics: metrics,
      bot_id: BOT_ID,
      team_id: TEAM_ID,
      bot_mention_keys: ["@alfred_p"],
      listener_id: listener_id,
      wall_clock: -> { @now },
      per_page: overrides.fetch(:per_page, 200)
    )

    { reconciler: reconciler, store: store, checkpoint: checkpoint, metrics: metrics }
  end

  def post_hash(id:, message: "@alfred_p run", create_at:, user_id: "user1", root_id: "",
                channel_id: CHANNEL_ID, mentions: nil, metadata: nil, last_reply_at: 0, reply_count: 0, update_at: nil)
    post = {
      "id" => id,
      "user_id" => user_id,
      "channel_id" => channel_id,
      "message" => message,
      "root_id" => root_id,
      "create_at" => create_at,
      "update_at" => update_at || create_at,
      "delete_at" => 0,
      "type" => "",
      "last_reply_at" => last_reply_at,
      "reply_count" => reply_count
    }
    post["mentions"] = mentions unless mentions.nil?
    post["metadata"] = metadata unless metadata.nil?
    post
  end

  def item_path(post_id)
    File.join(@input_dir, "#{post_id}.yml")
  end

  def standard_http(posts_response:, threads: {}, users: { "user1" => "alice", "user2" => "bob" })
    FakeHttp.new do |req|
      case req.path
      when "/api/v4/teams/#{TEAM_ID}/channels/name/agent-runs"
        FakeSuccess.new(JSON.generate("id" => CHANNEL_ID, "name" => "agent-runs"))
      when %r{\A/api/v4/channels/#{CHANNEL_ID}/posts}
        body = posts_response.respond_to?(:call) ? posts_response.call(req) : posts_response
        body.is_a?(Net::HTTPResponse) ? body : FakeSuccess.new(JSON.generate(body))
      when %r{\A/api/v4/posts/([^/]+)/thread}
        root_id = Regexp.last_match(1)
        body = threads.fetch(root_id, { "order" => [], "posts" => {}, "has_next" => false })
        FakeSuccess.new(JSON.generate(body))
      when %r{\A/api/v4/users/([^/]+)}
        uid = Regexp.last_match(1)
        if users.key?(uid)
          FakeSuccess.new(JSON.generate("id" => uid, "username" => users[uid]))
        else
          FakeClientError.new("404", "not found")
        end
      else
        raise "unexpected HTTP #{req.method} #{req.path}"
      end
    end
  end

  def test_first_run_sets_cursor_to_now_without_backfilling_history
    env = build_env
    http = standard_http(posts_response: { "order" => [], "posts" => {} })

    stub_net_http(http) { env[:reconciler].reconcile_once(reason: :startup) }

    assert_equal ms(@now), env[:checkpoint].cursor_for(CHANNEL_ID)
    assert_empty Dir.glob(File.join(@input_dir, "*.yml"))
    assert_equal 1, http.requests.size, "first run only resolves channel id, no post backfill"
  end

  def test_websocket_missed_event_is_recovered_by_rest
    env = build_env
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 120), channel_name: "agent-runs")
    missed = post_hash(id: "p-miss", message: "@alfred_p qa PDD-1", create_at: ms(@now - 30))
    http = standard_http(posts_response: { "order" => ["p-miss"], "posts" => { "p-miss" => missed } })

    result = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }

    assert result[:ok]
    assert_equal 1, result[:recovered]
    assert File.exist?(item_path("p-miss"))
    item = YAML.safe_load(File.read(item_path("p-miss")))
    assert_equal "@alfred_p qa PDD-1", item["message"]
    assert_equal CHANNEL_ID, item["channel_id"]
    assert_equal "p-miss", item["root_id"]
    assert_equal "@alice", item["sender"]
    assert_equal "agent-runs", item["channel_name"]
    assert_equal "p-miss", item["post_id"]
    assert_equal "reconciler", item["source"]
    assert_equal 1, env[:metrics].snapshot["recovered_mentions"]
    assert_equal ms(@now), env[:checkpoint].cursor_for(CHANNEL_ID)
    assert_equal @now.iso8601, env[:metrics].snapshot["last_reconcile_at"]
  end

  def test_supervisor_down_15_minutes_recovers_missed_commands
    env = build_env
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 900), channel_name: "agent-runs")
    p1 = post_hash(id: "down-1", message: "@alfred_p status", create_at: ms(@now - 800))
    p2 = post_hash(id: "down-2", message: "@alfred_p finish PDD-2", create_at: ms(@now - 300), user_id: "user2")
    http = standard_http(posts_response: { "order" => %w[down-2 down-1], "posts" => { "down-1" => p1, "down-2" => p2 } })

    result = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :startup) }

    assert_equal 2, result[:recovered]
    assert File.exist?(item_path("down-1"))
    assert File.exist?(item_path("down-2"))
  end

  def test_rest_and_websocket_simultaneous_post_creates_single_work_item
    env = build_env
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 60), channel_name: "agent-runs")
    post = post_hash(id: "dup-1", message: "@alfred_p ping", create_at: ms(@now - 10))
    http = standard_http(posts_response: { "order" => ["dup-1"], "posts" => { "dup-1" => post } })

    ws_thread = Thread.new do
      env[:store].create_if_absent(
        post_id: "dup-1", message: post["message"], channel_id: CHANNEL_ID,
        root_id: "", sender: "@alice", channel_name: "agent-runs", source: "websocket"
      )
    end
    rest_thread = Thread.new do
      stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }
    end
    ws_thread.join
    rest_thread.join

    assert_equal ["dup-1.yml"], Dir.glob(File.join(@input_dir, "*.yml")).map { |p| File.basename(p) }
  end

  def test_already_done_or_failed_items_are_not_recreated_or_flagged_stale
    env = build_env
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 7200), channel_name: "agent-runs")
    File.write(File.join(@archive_dir, "done-old.yml"), "done\n")
    File.write(File.join(@failed_dir, "fail-old.yml"), "failed\n")

    p_done = post_hash(id: "done-old", create_at: ms(@now - 3600))
    p_fail = post_hash(id: "fail-old", create_at: ms(@now - 3500))
    http = standard_http(posts_response: { "order" => %w[fail-old done-old], "posts" => { "done-old" => p_done, "fail-old" => p_fail } })

    result = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }

    assert_equal 0, result[:recovered]
    assert_equal 0, result[:stale_skips]
    assert_equal 2, result[:duplicates]
    assert_empty Dir.glob(File.join(@input_dir, "*.yml"))
    assert_equal({}, env[:checkpoint].stale_skips)
  end

  def test_pagination_and_two_thread_commands_create_two_work_items
    env = build_env(per_page: 2)
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 300), channel_name: "agent-runs")

    root = post_hash(id: "root1", message: "thread start", create_at: ms(@now - 250),
                     last_reply_at: ms(@now - 20), reply_count: 2)
    noise = post_hash(id: "noise1", message: "unrelated", create_at: ms(@now - 100))
    older_cmd = post_hash(id: "cmd-page2", message: "@alfred_p older", create_at: ms(@now - 280))

    reply1 = post_hash(id: "reply1", message: "@alfred_p step 1", create_at: ms(@now - 50), root_id: "root1")
    reply2 = post_hash(id: "reply2", message: "@alfred_p step 2", create_at: ms(@now - 20), root_id: "root1")

    posts_handler = lambda do |req|
      if req.path.include?("since=")
        {
          "order" => %w[noise1 root1],
          "posts" => { "noise1" => noise, "root1" => root },
          "prev_post_id" => "cmd-page2"
        }
      elsif req.path.include?("before=root1")
        {
          "order" => ["cmd-page2"],
          "posts" => { "cmd-page2" => older_cmd },
          "prev_post_id" => ""
        }
      else
        { "order" => [], "posts" => {} }
      end
    end

    threads = {
      "root1" => {
        "order" => %w[reply2 reply1 root1],
        "posts" => { "root1" => root, "reply1" => reply1, "reply2" => reply2 },
        "has_next" => false
      }
    }

    http = standard_http(posts_response: posts_handler, threads: threads)
    result = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }

    assert_equal 3, result[:recovered]
    assert_equal %w[cmd-page2.yml reply1.yml reply2.yml],
                 Dir.glob(File.join(@input_dir, "*.yml")).map { |p| File.basename(p) }.sort
    assert_equal "root1", YAML.safe_load(File.read(item_path("reply1")))["root_id"]
    assert_equal "root1", YAML.safe_load(File.read(item_path("reply2")))["root_id"]
  end

  def test_rest_429_and_500_keep_cursor_and_retry_on_next_pass
    %w[429 500].each do |code|
      saved_cursor = ms(@now - 120)
      env = build_env(listener_id: "wf:err-#{code}")
      env[:checkpoint].set_cursor(CHANNEL_ID, saved_cursor, channel_name: "agent-runs")

      calls = 0
      post = post_hash(id: "retry-#{code}", message: "@alfred_p retry", create_at: ms(@now - 30))
      http = standard_http(posts_response: lambda do |_req|
        calls += 1
        if calls == 1
          code == "429" ? FakeClientError.new("429", "rate limited") : FakeServerError.new
        else
          { "order" => [post["id"]], "posts" => { post["id"] => post } }
        end
      end)

      first = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }
      refute first[:ok]
      assert_equal saved_cursor, env[:checkpoint].cursor_for(CHANNEL_ID), "cursor must not advance on HTTP #{code}"
      assert_equal 1, env[:metrics].snapshot["rest_errors"]

      second = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }
      assert second[:ok]
      assert_equal 1, second[:recovered]
      assert File.exist?(item_path(post["id"]))
      assert_equal ms(@now), env[:checkpoint].cursor_for(CHANNEL_ID)
    end
  end

  def test_command_older_than_max_replay_age_is_skipped_and_recorded
    env = build_env
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 3600), channel_name: "agent-runs")
    stale = post_hash(id: "stale-cmd", message: "@alfred_p apply PDD-99", create_at: ms(@now - 2700))
    http = standard_http(posts_response: { "order" => ["stale-cmd"], "posts" => { "stale-cmd" => stale } })

    first = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :startup) }
    assert_equal 0, first[:recovered]
    assert_equal 1, first[:stale_skips]
    refute File.exist?(item_path("stale-cmd"))
    assert env[:checkpoint].stale_skip_recorded?("stale-cmd")
    assert_equal 1, env[:metrics].snapshot["stale_skips"]
    assert(@events.any? { |ev| ev["event"] == "mattermost.reconcile.stale_skip" && ev["post_id"] == "stale-cmd" })

    # Second overlap pass must not double-count the same stale skip.
    second = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }
    assert_equal 0, second[:stale_skips]
    assert_equal 1, env[:metrics].snapshot["stale_skips"]
  end

  def test_mention_matching_respects_boundaries_self_posts_and_direct_users
    env = build_env("channels" => ["agent-runs"], "direct_users" => ["alexander.shvaykin"])
    env[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 120), channel_name: "agent-runs")

    posts = {
      "self" => post_hash(id: "self", user_id: BOT_ID, message: "@alfred_p self", create_at: ms(@now - 50)),
      "prefix" => post_hash(id: "prefix", message: "@alfred_prod nope", create_at: ms(@now - 45)),
      "email" => post_hash(id: "email", message: "mail@alfred_p.io nope", create_at: ms(@now - 40)),
      "explicit-miss" => post_hash(id: "explicit-miss", message: "@alfred_p", mentions: ["someone-else"], create_at: ms(@now - 35)),
      "valid" => post_hash(id: "valid", message: "hi @alfred_p!", create_at: ms(@now - 30))
    }
    http = standard_http(posts_response: { "order" => posts.keys, "posts" => posts })
    result = stub_net_http(http) { env[:reconciler].reconcile_once(reason: :periodic) }

    assert_equal 1, result[:recovered]
    assert_equal ["valid.yml"], Dir.glob(File.join(@input_dir, "*.yml")).map { |p| File.basename(p) }
  end

  def test_hung_rest_api_on_one_listener_does_not_block_other_listener
    started_a = Queue.new
    release_a = Queue.new
    finished_b = Queue.new

    dir_b = Dir.mktmpdir("mm-reconciler-b")
    %w[inbox done failed state].each { |sub| FileUtils.mkdir_p(File.join(dir_b, sub)) }

    env_a = build_env(listener_id: "wf:hung-a")
    env_a[:checkpoint].set_cursor(CHANNEL_ID, ms(@now - 60), channel_name: "agent-runs")

    trigger_b = {
      "base_url" => "https://mm.example.com",
      "token" => "bot-token",
      "team" => "eng",
      "channels" => ["agent-runs"],
      "input_dir" => File.join(dir_b, "inbox"),
      "archive_dir" => File.join(dir_b, "done"),
      "failed_dir" => File.join(dir_b, "failed"),
      "reconciliation" => {
        "enabled" => true,
        "interval_seconds" => 60,
        "overlap_seconds" => 60,
        "max_replay_age_seconds" => 1800,
        "state_dir" => File.join(dir_b, "state")
      }
    }
    store_b = AgentDaemon::Mattermost::WorkItemStore.new(
      input_dir: trigger_b["input_dir"], archive_dir: trigger_b["archive_dir"], failed_dir: trigger_b["failed_dir"]
    )
    cp_b = AgentDaemon::Mattermost::CheckpointStore.new(state_dir: File.join(dir_b, "state"), listener_id: "wf:fast-b")
    cp_b.set_cursor("chanB", ms(@now - 60), channel_name: "agent-runs")
    metrics_b = AgentDaemon::Mattermost::Metrics.new(listener_id: "wf:fast-b")
    reconciler_b = AgentDaemon::Mattermost::Reconciler.new(
      trigger_b, @shutdown, work_item_store: store_b, checkpoint_store: cp_b, metrics: metrics_b,
      bot_id: BOT_ID, team_id: TEAM_ID, bot_mention_keys: ["@alfred_p"], listener_id: "wf:fast-b", wall_clock: -> { @now }
    )

    post_b = post_hash(id: "fast-b-1", message: "@alfred_p ok", create_at: ms(@now - 10), channel_id: "chanB")
    routing_http = FakeHttp.new do |req|
      if req.path == "/api/v4/teams/#{TEAM_ID}/channels/name/agent-runs"
        if Thread.current.name&.include?("hung-a")
          started_a << true
          release_a.pop
          FakeSuccess.new(JSON.generate("id" => CHANNEL_ID, "name" => "agent-runs"))
        else
          FakeSuccess.new(JSON.generate("id" => "chanB", "name" => "agent-runs"))
        end
      elsif req.path.start_with?("/api/v4/channels/chanB/posts")
        FakeSuccess.new(JSON.generate("order" => ["fast-b-1"], "posts" => { "fast-b-1" => post_b }))
      elsif req.path.start_with?("/api/v4/channels/#{CHANNEL_ID}/posts")
        FakeSuccess.new(JSON.generate("order" => [], "posts" => {}))
      elsif req.path.start_with?("/api/v4/users/user1")
        FakeSuccess.new(JSON.generate("id" => "user1", "username" => "alice"))
      else
        raise "unexpected #{req.path}"
      end
    end

    stub_net_http(routing_http) do
      env_a[:reconciler].start
      assert started_a.pop(timeout: 2), "listener A reconciler did not start"

      reconciler_b.start
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 2
      until File.exist?(File.join(trigger_b["input_dir"], "fast-b-1.yml")) || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.02
      end
      finished_b << File.exist?(File.join(trigger_b["input_dir"], "fast-b-1.yml"))

      release_a << true
      env_a[:reconciler].stop(timeout: 2)
      reconciler_b.stop(timeout: 2)
    end

    assert finished_b.pop, "listener B must recover mentions even while listener A REST is hung"
  ensure
    release_a << true if release_a&.empty?
    FileUtils.remove_entry(dir_b) if dir_b && File.directory?(dir_b)
  end
end
