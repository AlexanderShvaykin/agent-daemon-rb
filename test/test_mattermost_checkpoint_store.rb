# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "json"

class TestMattermostCheckpointStore < Minitest::Test
  include LogStubbing

  def setup
    stub_null_logger!
    @dir = Dir.mktmpdir("mm-checkpoint-store")
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
    restore_logger!
  end

  def build_store(listener_id: "wf:bot", max_stale_skips: 500, on_load_error: nil)
    AgentDaemon::Mattermost::CheckpointStore.new(
      state_dir: @dir,
      listener_id: listener_id,
      max_stale_skips: max_stale_skips,
      on_load_error: on_load_error
    )
  end

  def test_per_listener_isolation_and_atomic_persistence
    store_a = build_store(listener_id: "wf:bot-a")
    store_b = build_store(listener_id: "wf:bot-b")

    refute_equal store_a.path, store_b.path
    assert_equal 1_700_000_001_000, store_a.set_cursor("c1", 1_700_000_001_000, channel_name: "agent-runs")
    assert_equal 1_700_000_002_000, store_b.set_cursor("c1", 1_700_000_002_000, channel_name: "agent-runs")

    # Cursor never moves backwards.
    assert_equal 1_700_000_001_000, store_a.set_cursor("c1", 1_700_000_000_000, channel_name: "agent-runs")

    # Reload from disk.
    reloaded_a = build_store(listener_id: "wf:bot-a")
    reloaded_b = build_store(listener_id: "wf:bot-b")
    assert_equal 1_700_000_001_000, reloaded_a.cursor_for("c1")
    assert_equal 1_700_000_002_000, reloaded_b.cursor_for("c1")

    # No temp files left behind.
    assert_equal %w[wf--bot-a.json wf--bot-b.json], (Dir.entries(@dir) - %w[. ..]).sort
  end

  def test_stale_skips_and_health_persist_with_cap
    store = build_store(max_stale_skips: 2)
    store.record_stale_skip("post_id" => "old1", "age_seconds" => 2000)
    store.record_stale_skip("post_id" => "old2", "age_seconds" => 2100)
    store.record_stale_skip("post_id" => "old3", "age_seconds" => 2200)
    store.update_health("websocket_state" => "connected", "recovered_mentions" => 4)

    reloaded = build_store
    refute reloaded.stale_skip_recorded?("old1")
    assert reloaded.stale_skip_recorded?("old2")
    assert reloaded.stale_skip_recorded?("old3")
    assert_equal "connected", reloaded.snapshot.dig("health", "websocket_state")
    assert_equal 4, reloaded.snapshot.dig("health", "recovered_mentions")
  end

  def test_corrupted_json_starts_empty_and_calls_on_load_error
    errors = []
    target = File.join(@dir, "wf--bot.json")
    File.write(target, "{not valid json")

    store = build_store(on_load_error: ->(err) { errors << err })

    assert_equal 1, errors.size
    assert_nil store.cursor_for("c1")
    assert_equal({}, store.stale_skips)
  end
end
