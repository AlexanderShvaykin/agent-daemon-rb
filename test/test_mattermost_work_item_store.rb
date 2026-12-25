# frozen_string_literal: true

require "test_helper"
require "tmpdir"
require "fileutils"
require "yaml"

class TestMattermostWorkItemStore < Minitest::Test
  def setup
    @dir = Dir.mktmpdir("mm-work-item-store")
    @input_dir = File.join(@dir, "inbox")
    @archive_dir = File.join(@dir, "done")
    @failed_dir = File.join(@dir, "failed")
    [@input_dir, @archive_dir, @failed_dir].each { |d| FileUtils.mkdir_p(d) }
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
  end

  def build_store(max_seen: 10_000)
    AgentDaemon::Mattermost::WorkItemStore.new(
      input_dir: @input_dir,
      archive_dir: @archive_dir,
      failed_dir: @failed_dir,
      max_seen: max_seen
    )
  end

  def create_item(store, post_id:, root_id: "", message: "@bot hi", source: "websocket")
    store.create_if_absent(
      post_id: post_id,
      message: message,
      channel_id: "chan1",
      root_id: root_id,
      sender: "@alice",
      channel_name: "town-square",
      source: source
    )
  end

  def test_atomic_publish_writes_valid_yaml_without_temp_files
    store = build_store

    outcome = create_item(store, post_id: "p1", source: "reconciler")

    assert_equal :created, outcome
    entries = Dir.entries(@input_dir) - %w[. ..]
    assert_equal ["p1.yml"], entries
    item = YAML.safe_load(File.read(File.join(@input_dir, "p1.yml")))
    assert_equal "p1", item["post_id"]
    assert_equal "p1", item["root_id"]
    assert_equal "reconciler", item["source"]
    assert_equal "@alice", item["sender"]
  end

  def test_concurrent_websocket_and_rest_create_single_work_item
    store = build_store
    barrier = Queue.new
    outcomes = Queue.new

    threads = %w[websocket reconciler websocket reconciler].map do |source|
      Thread.new do
        barrier.pop
        outcomes << create_item(store, post_id: "race1", source: source)
      end
    end
    4.times { barrier << true }
    threads.each(&:join)

    results = 4.times.map { outcomes.pop }
    assert_equal 1, results.count(:created)
    assert_equal 3, results.count(:duplicate)
    assert_equal ["race1.yml"], Dir.glob(File.join(@input_dir, "*.yml")).map { |p| File.basename(p) }
  end

  def test_dedup_persists_across_restart_and_moves_between_dirs
    store1 = build_store
    assert_equal :created, create_item(store1, post_id: "p2")

    # Simulate consumer moving file from inbox to done across restart.
    FileUtils.mv(File.join(@input_dir, "p2.yml"), File.join(@archive_dir, "p2.yml"))
    store2 = build_store
    assert store2.already_seen?("p2")
    assert_equal :duplicate, create_item(store2, post_id: "p2", source: "reconciler")

    # Also protect against failed directory.
    assert_equal :created, create_item(store2, post_id: "p3")
    FileUtils.mv(File.join(@input_dir, "p3.yml"), File.join(@failed_dir, "p3.yml"))
    store3 = build_store
    assert store3.already_seen?("p3")
    assert_equal :duplicate, create_item(store3, post_id: "p3", source: "reconciler")

    # Even if file is deleted after being seen in-process, seen set blocks replay.
    File.unlink(File.join(@archive_dir, "p2.yml"))
    assert_equal :duplicate, create_item(store1, post_id: "p2", source: "reconciler")
  end

  def test_two_commands_in_same_thread_create_two_work_items
    store = build_store

    assert_equal :created, create_item(store, post_id: "cmd1", root_id: "root-thread", message: "@bot qa")
    assert_equal :created, create_item(store, post_id: "cmd2", root_id: "root-thread", message: "@bot finish")

    files = Dir.glob(File.join(@input_dir, "*.yml")).map { |p| File.basename(p) }.sort
    assert_equal %w[cmd1.yml cmd2.yml], files
  end
end
