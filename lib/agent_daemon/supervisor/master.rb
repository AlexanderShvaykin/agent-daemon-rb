# frozen_string_literal: true

require_relative "../../agent_daemon"
require_relative "config"
require_relative "runner_supervisor"
require_relative "restart_control"
require_relative "state_registry"
require_relative "event_bus"
require_relative "fleet"
require_relative "activity_log"
require_relative "redactor"
require_relative "output_pipeline"
require_relative "output_buffers"
require_relative "console/server"
require_relative "history/database"
require_relative "history/writer"
require_relative "history/reader"

module AgentDaemon
  module Supervisor
    # Boots every workflow's runners and Messenger as threads in one MRI
    # process, sharing exactly one ShutdownFlag (AD-1/FR5) and exactly one
    # EventMachine reactor across all workflows' mattermost runners (AD-13).
    #
    # Each factory constructs the exact same core classes the standalone
    # Daemon uses, from each workflow's own unchanged AgentDaemon::Config,
    # plus a per-generation sink bundle carrying the (workflow, runner)
    # composite identity — AC4's per-runner behavioral guarantee holds by
    # construction.
    #
    # Crash auto-restart, generation minting, and the non-blocking restart
    # delay all live one layer down: each thread key is wrapped in a
    # RunnerSupervisor (Story 1.5), and #start drives all of them through a
    # single non-blocking tick loop instead of the old idle wait.
    class Master
      # Per-thread join timeout for the drain (AC2). Exposed as the default of
      # an initialize kwarg so tests can inject a short timeout instead of
      # waiting out the real 30s — same pattern as RunnerSupervisor's
      # RESTART_DELAY / restart_delay:.
      JOIN_TIMEOUT = 30

      # Builds the console server from the config's `console` block. Injectable
      # for the same reason join_timeout is: a test must be able to make the
      # console fail on purpose and watch the fleet carry on regardless.
      CONSOLE_FACTORY = lambda do |console_config, fleet, activity_log, event_bus, state_registry, output_buffers,
                                   restart_control: nil, history: nil|
        Console::Server.new(
          console_config,
          fleet: fleet,
          activity_log: activity_log,
          event_bus: event_bus,
          state_registry: state_registry,
          output_buffers: output_buffers,
          restart_control: restart_control,
          history: history
        )
      end

      # Opens the history store from the config's `history` block. Injectable
      # for the same reason console_factory is: a test must be able to make
      # history fail on purpose and watch the fleet carry on regardless.
      HISTORY_OPENER = lambda do |history_config|
        History::Database.open(
          path: history_config["database_path"],
          busy_timeout_ms: history_config["busy_timeout_ms"]
        )
      end

      # Builds the single history writer (Story 5.2). Injectable so a test can
      # make it fail on purpose and watch history degrade without the fleet.
      # The writer also observes the output pipeline (Story 5.4) and caps each
      # run's stored output at the live buffer's output_buffer_bytes.
      HISTORY_WRITER_FACTORY = lambda do |database, event_bus, output_pipeline, roster, supervisor_config|
        history_config = supervisor_config.history
        History::Writer.new(database: database, event_bus: event_bus, roster: roster,
                            output_pipeline: output_pipeline,
                            output_buffer_bytes: supervisor_config.output_buffer_bytes,
                            retry_count: history_config["write_retry_count"],
                            backoff_ceiling_ms: history_config["write_retry_backoff_ceiling_ms"],
                            retention_days: history_config["retention_days"],
                            prune_interval_seconds: history_config["prune_interval_seconds"],
                            prune_batch_size: history_config["prune_batch_size"])
      end

      # Builds the console's query-only history reader (Story 5.5): a second
      # connection, never the writer's. Construction does no IO. `status` is
      # the writer's in-memory status callable (Story 5.6).
      HISTORY_READER_FACTORY = lambda do |history_config, status|
        History::Reader.new(path: history_config["database_path"],
                            busy_timeout_ms: history_config["busy_timeout_ms"],
                            page_size: history_config["page_size"], status: status)
      end

      attr_reader :state_registry, :event_bus, :output_pipeline, :output_buffers
      attr_reader :history, :history_writer, :history_reader

      def initialize(supervisor_config, join_timeout: JOIN_TIMEOUT, console_factory: CONSOLE_FACTORY,
                     history_opener: HISTORY_OPENER, history_writer_factory: HISTORY_WRITER_FACTORY,
                     history_reader_factory: HISTORY_READER_FACTORY)
        @config = supervisor_config
        @join_timeout = join_timeout
        @console_factory = console_factory
        @history_opener = history_opener
        @history_writer_factory = history_writer_factory
        @history_reader_factory = history_reader_factory
        @history = nil
        @history_state = nil
        @history_writer = nil
        @history_reader = nil
        @shutdown_flag = AgentDaemon::ShutdownFlag.new
        @entity_factories = {}
        @entity_ids = {}
        @log_levels = {}
        @supervisors = {}
        @roster = []
        @workflow_docs = {}
        @console = nil
        @console_dead = false
        @state_registry = StateRegistry.new
        @event_bus = EventBus.new(capacity: supervisor_config.event_bus_capacity)
        redactor = Redactor.new(known_secrets(supervisor_config))
        @output_pipeline = OutputPipeline.new(
          redactor: redactor,
          max_line_bytes: supervisor_config.output_buffer_bytes
        )
        @output_buffers = OutputBuffers.new(capacity_bytes: supervisor_config.output_buffer_bytes)
        @output_pipeline.subscribe(@output_buffers)
        warn_if_secret_exceeds_forced_cut_hold_back(redactor, supervisor_config)
      end

      # nil until #start, then :ready, :disabled or :degraded. A ready store
      # whose writer lost a batch or died reads as :degraded (Story 5.3).
      def history_state
        return :degraded if @history_state == :ready && @history_writer&.degraded?

        @history_state
      end

      def start
        Log.info("Supervisor starting (#{@config.workflows.size} workflow(s))")
        setup_signal_handlers
        build_factories
        # Before any supervisor exists, so the store is ready and the history
        # writer's bus cursor exists before the first entity spawns.
        open_history
        build_supervisors
        start_supervisors
        start_console
        begin
          supervise_until_shutdown
          wait_for_threads
        ensure
          # Take the inbound surface down FIRST: the console reads master-owned
          # state, so no request thread should observe a half-finalized fleet.
          stop_console
          # The sweep is the last-resort orphan guard, so it must also run when
          # supervision or the drain raised — that is exactly when an agent is
          # most likely to be left behind.
          finalize_supervisors
          sweep_orphaned_agents
          close_history
        end
        Log.info("Supervisor stopped")
      end

      private

      # Every value `secret()` resolved anywhere in the fleet's configuration:
      # the supervisor's own plus EVERY workflow's, because a workflow secret
      # the supervisor config never referenced must still be redacted (and
      # vice versa). The returned array is handed straight to the Redactor and
      # never retained, logged, or exposed.
      def known_secrets(supervisor_config)
        supervisor_config.resolved_secrets +
          supervisor_config.workflows.filter_map { |w| w[:config] }.flat_map(&:resolved_secrets)
      end

      # The pipeline's forced cut holds back at most output_buffer_bytes / 2
      # unemitted bytes, so a still-arriving single-line secret longer than
      # that can be split across two forced records and leak unredacted. The
      # operator can close the window by raising output_buffer_bytes; the log
      # line names the lengths only, never a value.
      def warn_if_secret_exceeds_forced_cut_hold_back(redactor, supervisor_config)
        hold_back_cap = supervisor_config.output_buffer_bytes / 2
        return if redactor.max_value_length <= hold_back_cap

        Log.warn(
          "A known secret is #{redactor.max_value_length} bytes, larger than the " \
          "#{hold_back_cap}-byte forced-cut hold-back (output_buffer_bytes / 2); " \
          "if it arrives on one line without a newline for #{supervisor_config.output_buffer_bytes} bytes " \
          "it may be split across records and escape redaction. Raise output_buffer_bytes to cover it."
        )
      end

      def setup_signal_handlers
        %w[INT TERM].each do |signal|
          trap(signal) do
            @shutdown_flag.set!
            $stderr.write("Received SIG#{signal}, shutting down...\n")
          end
        end
      end

      def build_supervisors
        @entity_factories.each do |key, factory|
          @supervisors[key] = RunnerSupervisor.new(
            @entity_ids.fetch(key),
            entity_factory: factory,
            shutdown_flag: @shutdown_flag,
            log_level: @log_levels[key],
            sinks_factory: read_model_sinks_factory(key)
          )
        end
        supervisors_by_console_id = @supervisors.each_with_object({}) do |(key, supervisor), by_id|
          by_id[RunnerIdentity.key_for(@entity_ids.fetch(key))] = supervisor
        end
        @restart_control = RestartControl.new(supervisors: supervisors_by_console_id, shutdown_flag: @shutdown_flag)
      end

      # The supervised fleet's sink bundle. It deliberately does NOT mirror
      # RunnerSupervisor#default_sinks_factory: all three sinks diverge, and
      # the divergence is the point. State and event go to the Master's own
      # StateRegistry/EventBus — the read model (AD-4) every Epic 2 observer
      # reads — and output goes to the Master's OutputPipeline. Only the
      # Master owns those; RunnerSupervisor's default serves the
      # no-supervisor path and stays Null on purpose.
      #
      # GenerationStamp implements #publish only, so it cannot decorate the
      # output protocol; the pipeline's own per-generation ingress carries the
      # stamp instead (DR6).
      def read_model_sinks_factory(key)
        entity_id = @entity_ids.fetch(key)
        lambda do |generation|
          Sinks::Bundle.new(
            entity_id: entity_id,
            state: GenerationStamp.new(generation, @state_registry),
            event: GenerationStamp.new(generation, @event_bus),
            output: @output_pipeline.ingress(generation)
          )
        end
      end

      def start_supervisors
        @supervisors.each_value(&:spawn!)
      end

      # Must tolerate being called before build_factories (@roster is [] from
      # initialize), so it yields an empty fleet rather than a
      # NoMethodError — several existing tests call start_console with no
      # build_factories first.
      def fleet
        @fleet ||= Fleet.new(roster: @roster, state_registry: @state_registry,
                             restart_delay: RunnerSupervisor::RESTART_DELAY,
                             restart_warning_margin: @config.restart_warning_margin_seconds,
                             workflow_docs: @workflow_docs)
      end

      def activity_log
        @activity_log ||= ActivityLog.new(event_bus: @event_bus)
      end

      # AC7 / AD-3 / NFR4: the console is an observer, so a console fault is
      # never a fleet fault. A bind collision or an OAuth misconfiguration is
      # logged and the supervision loop runs on without a console.
      def start_console
        return if @config.console.nil?

        console = @console_factory.call(
          @config.console, fleet, activity_log, @event_bus, @state_registry, @output_buffers,
          restart_control: @restart_control, history: @history_reader
        )
        console.start
        @console = console
        Log.info("[Console] listening on #{@config.console['bind']}:#{console.port}")
      rescue => e
        # @console stays nil, so stop_console has nothing to take down. The
        # class is part of the message because every start-time failure mode
        # (EADDRINUSE, a bad base_url, an OAuth misconfiguration) arrives here
        # as one log line and nothing else.
        Log.error("[Console] failed to start, continuing without it: #{e.class}: #{e.message}")
      end

      # History is an observer, never a fleet dependency (Epic 5): any failure
      # to open it (sqlite3 missing, a bad path, unsafe permissions, a newer
      # schema) is one [History] log line and an explicit :degraded state. The
      # line carries the path and the error, never DB contents.
      def open_history
        history_config = @config.history
        unless history_config["enabled"]
          @history_state = :disabled
          Log.info("[History] disabled by configuration")
          return
        end

        @history = @history_opener.call(history_config)
        @history_state = :ready
        Log.info("[History] opened #{history_config['database_path']}")
        start_history_writer
        build_history_reader(history_config)
      rescue StandardError, ScriptError => e
        @history = nil
        @history_state = :degraded
        Log.error("[History] unavailable, continuing without it: #{history_config['database_path']}: " \
                  "#{e.class}: #{e.message}")
      end

      # The roster is complete here (build_factories ran first), and the
      # writer subscribes to the bus and the output pipeline in its
      # constructor, so every event and line any entity publishes reaches it.
      # A writer that cannot be built or started degrades history like an
      # open failure does.
      def start_history_writer
        writer = @history_writer_factory.call(@history, @event_bus, @output_pipeline, @roster, @config)
        writer.start
        @history_writer = writer
      rescue StandardError, ScriptError => e
        @history_state = :degraded
        Log.error("[History] writer failed to start, continuing without history: #{e.class}: #{e.message}")
        begin
          @history.close
        rescue StandardError
          nil
        end
        @history = nil
      end

      # Only for a store whose writer is running. A reader that cannot be
      # built leaves the console showing history as unavailable; the writer
      # and the fleet are unaffected.
      def build_history_reader(history_config)
        return unless @history && @history_writer

        @history_reader = @history_reader_factory.call(history_config, @history_writer.method(:status))
      rescue StandardError, ScriptError => e
        Log.error("[History] reader unavailable, the console will show history as unavailable: " \
                  "#{e.class}: #{e.message}")
      end

      # The reader closes first (the console is already down), rescued, so a
      # writer stop that returns early below never leaves it open.
      def close_history_reader
        @history_reader&.close
      rescue StandardError => e
        Log.error("[History] failed to close the console reader: #{e.class}: #{e.message}")
      end

      # The writer stops first: its final drain commits what it has already
      # read. A writer still running after the flush deadline may be inside a
      # transaction, so the store is then left for process exit to close, and
      # what it had not flushed is counted in the log (Story 5.3).
      def close_history
        close_history_reader
        return unless @history

        flush_seconds = @config.history["shutdown_flush_seconds"]
        if @history_writer && !@history_writer.stop(timeout: flush_seconds)
          Log.warn("[History] writer did not finish within #{flush_seconds}s; #{@history_writer.unflushed_count} " \
                   "accepted record(s) unflushed; leaving the store open")
          return
        end

        @history.close
      rescue StandardError => e
        Log.error("[History] failed to close #{@config.history['database_path']}: #{e.class}: #{e.message}")
      end

      # The console is not a supervised entity (AD-13 enumerates exactly three
      # kinds and this is none of them), so nothing restarts it. That is not a
      # reason to let it die unnoticed: without this, a dead Puma thread is
      # invisible until an operator's browser hangs.
      def check_console
        return unless @console && !@console_dead
        return if @console.running?

        @console_dead = true
        Log.error("[Console] server thread is no longer running; the console is down until the supervisor restarts")
      end

      # Rescued for the same reason the sweep sits in an ensure (Story 1.6): a
      # console that will not stop must not cost the fleet its orphan sweep.
      def stop_console
        return unless @console

        @console.stop
        Log.info("[Console] stopped")
      rescue => e
        Log.error("[Console] failed to stop: #{e.class}: #{e.message}")
      end

      # The only driver of every entity's state machine: non-blocking, ~1/s.
      # Replaces the old sleep(1) until flag idle wait — a crashed entity's
      # restart delay is now a recorded deadline inside its own supervisor,
      # never a blocking sleep here (AC1/C6).
      def supervise_until_shutdown
        until @shutdown_flag.value
          @supervisors.each_value(&:tick)
          check_console
          sleep(1)
        end
      end

      # AC2 fixes the timeout PER THREAD, so the worst case is sequential:
      # N wedged entities take N * @join_timeout before the sweep below runs.
      # Operator note: set the unit's TimeoutStopSec comfortably above that
      # (90-120s for a ~20-runner fleet) or systemd's own SIGKILL preempts the
      # drain and the orphan sweep.
      def wait_for_threads
        Log.info("Waiting for threads to finish...")
        @supervisors.each do |_key, supervisor|
          thread = supervisor.thread
          next unless thread

          thread.join(@join_timeout)
          Log.warn("#{supervisor.log_prefix} thread did not finish within #{@join_timeout}s") if thread.alive?
        end
      end

      # One last tick after the drain: an entity whose thread ended during
      # shutdown would otherwise stay frozen at {status: :running} in every
      # state sink, because the supervision loop exits the moment the flag is
      # set and never observes the death. Stragglers are still alive, so their
      # tick is a no-op.
      def finalize_supervisors
        @supervisors.each do |_key, supervisor|
          supervisor.tick
        rescue => e
          Log.error("#{supervisor.log_prefix} final tick failed: #{e.message}")
        end
      end

      # Orphan sweep (Task 4): a thread still alive after the join above never
      # observed the shared flag inside its own poll loop (wedged outside the
      # backend's select loop). Force-kill its last known in-flight agent
      # process group directly — never Thread#kill (AD-2a); the thread itself
      # is abandoned to process exit.
      def sweep_orphaned_agents
        @supervisors.each do |_key, supervisor|
          thread = supervisor.thread
          next unless thread&.alive?

          entity = supervisor.entity
          unless entity.respond_to?(:kill_in_flight_agent)
            Log.warn("#{supervisor.log_prefix} straggler #{entity.class} owns no agent to sweep, abandoning it to process exit")
            next
          end

          Log.warn("#{supervisor.log_prefix} sweeping orphaned agent after join timeout")
          begin
            entity.kill_in_flight_agent
          rescue => e
            # One entity's failure must not strand the rest of the fleet.
            Log.error("#{supervisor.log_prefix} sweep failed: #{e.message}")
          end
        end
      end

      def build_factories
        @config.workflows.each do |workflow|
          record_workflow_doc(workflow)
          build_runner_factories(workflow)
          build_messenger_factory(workflow)
        end

        build_reactor_factory
      end

      # Config-time prose for the console (Fleet::Doc). Absent keys yield no
      # entry at all, so a config written before descriptions existed simply
      # renders as it did before.
      def record_workflow_doc(workflow)
        config = workflow[:config]
        doc = Fleet::Doc.build(description: config.description, support: config.support)
        @workflow_docs[workflow[:name]] = doc if doc
      end

      def build_runner_factories(workflow)
        log_level = resolve_log_level(workflow[:config].logging["level"])
        workflow[:config].runners.zip(workflow[:identities]) do |runner_config, identity|
          key = identity.thread_key
          @entity_factories[key] = runner_factory_for(workflow[:config], runner_config)
          @entity_ids[key] = identity
          @log_levels[key] = log_level
          @roster << Fleet::Rostered.new(kind: :runner, workflow: workflow[:name], name: runner_config["name"],
                                          entity_id: identity,
                                          doc: Fleet::Doc.build(description: runner_config["description"],
                                                                support: runner_config["support"]),
                                          trigger_type: runner_config.dig("trigger", "type"))
        end
      end

      def build_messenger_factory(workflow)
        unless Messenger.configured?(workflow[:config].messenger)
          Log.info("[Messenger] transport is not configured for workflow #{workflow[:name]}, messenger thread will not start")
          return
        end

        config = workflow[:config]
        key = :"messenger:#{workflow[:name]}"
        entity_id = "messenger:#{workflow[:name]}"
        @entity_factories[key] = lambda do |bundle, cancel_token = nil|
          Messenger.new(config, @shutdown_flag, sinks: bundle, cancel_flag: cancel_token)
        end
        @entity_ids[key] = entity_id
        @log_levels[key] = resolve_log_level(config.logging["level"])
        @roster << Fleet::Rostered.new(kind: :messenger, workflow: workflow[:name], name: "messenger", entity_id: entity_id)
      end

      # Maps a workflow's `logging.level` string (e.g. "info") to a
      # ::Logger::Severity int via Log::SEVERITY — the same map the per-tag
      # gate compares against (Story 1.7 AC2). Validated against the known
      # level names so a null or typo'd level surfaces as a clear ConfigError
      # at boot instead of a cryptic NoMethodError/NameError from the master
      # thread (which would abort the whole fleet). Only the four gated
      # severities are supported here — that is the per-tag vocabulary.
      def resolve_log_level(level_string)
        level = level_string.to_s.downcase.to_sym
        unless Log::SEVERITY.key?(level)
          raise AgentDaemon::ConfigError,
                "invalid logging.level #{level_string.inspect} " \
                "(expected one of: #{Log::SEVERITY.keys.join(', ')})"
        end
        Log::SEVERITY.fetch(level)
      end

      # Mirrors Daemon#runner_factory_for's type dispatch exactly, but as a
      # callable receiving the per-generation Sinks::Bundle and optional
      # cancel token a RunnerSupervisor builds on each (re)spawn. Kept
      # duplicated rather than shared with Daemon (see Dev Notes design
      # decision 4).
      def runner_factory_for(config, runner_config)
        type = runner_config.fetch("trigger").fetch("type")
        message_dir = config.message_dir
        project_path = config.project_path
        tracker_config = config.tracker if type == "tracker"

        case type
        when "tracker"
          ->(bundle, cancel_token = nil) { Runner::Tracker.new(runner_config, message_dir, project_path, @shutdown_flag, tracker_config, sinks: bundle, cancel_flag: cancel_token) }
        when "file"
          ->(bundle, cancel_token = nil) { Runner::File.new(runner_config, message_dir, project_path, @shutdown_flag, sinks: bundle, cancel_flag: cancel_token) }
        when "mattermost"
          ->(bundle, cancel_token = nil) { Runner::Mattermost.new(runner_config, message_dir, project_path, @shutdown_flag, sinks: bundle, cancel_flag: cancel_token) }
        else
          raise ArgumentError, "Unknown trigger type #{type.inspect} in runner #{runner_config['name'].inspect}"
        end
      end

      # Generalizes Daemon#reactor_factory_for from per-config to fleet-wide:
      # EventMachine's reactor is a process singleton, so every workflow's
      # mattermost runners share exactly one reactor thread, no matter which
      # workflow they belong to. Its supervisor's respawn rebuilds ALL
      # listeners (accepted AD-13 caveat) — a mattermost runner's own
      # supervisor cycles only its file-poll consumer, never the listener.
      def build_reactor_factory
        mattermost_entries = @config.workflows.flat_map do |workflow|
          workflow[:config].runners
                           .select { |r| r.dig("trigger", "type") == "mattermost" }
                           .map { |runner_config| [workflow[:name], runner_config] }
        end
        return if mattermost_entries.empty?

        @entity_factories[:mattermost_reactor] = lambda do |bundle, cancel_token = nil|
          listeners = mattermost_entries.map do |workflow_name, runner_config|
            listener_id = RunnerIdentity.new(workflow: workflow_name, runner: runner_config.fetch("name")).log_tag
            Mattermost::Listener.new(runner_config.fetch("trigger"), @shutdown_flag, listener_id: listener_id)
          end
          Mattermost::Reactor.new(listeners, @shutdown_flag, sinks: bundle, cancel_flag: cancel_token)
        end
        @entity_ids[:mattermost_reactor] = "mattermost_reactor"
        @roster << Fleet::Rostered.new(kind: :reactor, workflow: nil, name: "mattermost_reactor", entity_id: @entity_ids[:mattermost_reactor])
        # The reactor is fleet-wide (AD-13) — one entity spanning every
        # workflow's mattermost runners — so it has no single owning workflow
        # to take a level from. Default to INFO; a listener's own lines
        # therefore carry [mattermost_reactor gen<N>], not a per-workflow tag
        # (accepted AD-13 consequence).
        @log_levels[:mattermost_reactor] = ::Logger::INFO
      end
    end
  end
end
