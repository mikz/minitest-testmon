# frozen_string_literal: true

require "fileutils"
require "minitest"
require "securerandom"
require "time"

module Minitest
  module Testmon
    class Runtime
      CHECKPOINT_TESTS = 25
      CHECKPOINT_SECONDS = 5
      CHECKPOINT_MAX_SECONDS = 30
      CHECKPOINT_COST_RATIO = 0.05

      attr_reader :selection

      def initialize(configuration:, registry:)
        @parent_pid = Process.pid
        @configuration = configuration.snapshot
        @snapshot = registry.snapshot(@configuration)
        @store = Store.new(
          @configuration.database_path,
          retained_reports: @configuration.retained_reports
        )
        @force_full = ENV["MINITEST_TESTMON_FULL"] == "1"
        @run_id = ENV["MINITEST_TESTMON_RUN_ID"] || SecureRandom.uuid
        @snapshots = {}.freeze
        @suite_input_ids = [].freeze
        @process_parallel = false
        @exit_state = nil
        @pending_checkpoints = {}
        @checkpoint_worker_ids = {}
        @worker_sequences = {}
        @last_checkpoint_at = monotonic_time
        @checkpoint_cost = 0.0
        @last_progress_at = @last_checkpoint_at
      end

      def install(options)
        installed = false
        ThreadContextPropagation.install!
        ConcurrentContextPropagation.install!
        ActionCableContextPropagation.install!
        @exit_state = options.fetch(:minitest_testmon_exit_state)
        discovered = discovered_tests(options)
        @discovered = discovered
        @store.acquire_lease!(run_id: @run_id)
        @snapshots = @store.snapshots_for(discovered)
        # A previous job's suite inputs belong to the tests it observed. Only
        # this job's shared inputs are required of every discovered test.
        @suite_input_ids = retained_suite_input_ids(@snapshots)
        if (directory = ENV["MINITEST_TESTMON_LAYERS"]) && !directory.empty?
          @suite_input_ids |= @snapshot.current_inputs.select(&:suite?).map(&:id)
          @layers = LayerCache.new(directory, @snapshot)
          remote = @layers.restore(discovered - @snapshots.keys)
          @snapshots = remote.merge(@snapshots).freeze
          warn "Testmon: loaded #{remote.size} shared traces for #{discovered.size} discovered tests."
        end
        @session = @snapshot.observe(
          tests: {discovered: discovered},
          selected: [],
          suite_input_ids: @suite_input_ids
        )
        Testmon.take_early_observations.each { |observation| @session.record(observation) }
        core_roots = @snapshot.ruby_inventory_roots
        core_paths = @snapshot.ruby_inventory_paths
        @collector = CoverageCollector.new(
          @session,
          resolver: @snapshot.context.resolver,
          allowed_roots: core_roots,
          allowed_paths: core_paths
        )
        core_observer = CoreObserver.new(
          @session,
          resolver: @snapshot.context.resolver,
          allowed_roots: core_roots,
          ruby_paths: core_paths,
          ruby_path_policy: RubyPathPolicy.new(@configuration),
          unhookable_ruby_paths: @snapshot.ruby_unhookable_paths,
          test_only: true,
          observe_files: @force_full || @snapshot.file_audit_required?,
          boundary_tracker: @collector
        ).start
        @session.attach_observer(core_observer)
        promote_native_sources(core_observer.native_source_locations)
        @process_parallel = rails_process_parallel?
        reject_unsupported_parallelism!(discovered)

        prepare_process_run if @process_parallel
        @current_inputs = current_inputs
        @selection = choose_selection
        unless @session.startup_complete?
          @selection = Selection.new(
            discovered: discovered,
            selected: discovered,
            reasons_by_test: discovered.to_h { |test_id| [test_id, ["provider_incomplete"]] },
            base_revision: @store.revision
          )
        end
        retained = @suite_input_ids
        if @layers && @selection.selected.any?
          retained |= retained_suite_input_ids(@snapshots.slice(*@selection.selected))
        end
        @session.retain_suite_input_ids!((@selection.selected == discovered && !focused_run?(options)) ? [] : retained)
        @store.start_execution(run_id: @run_id, selection: @selection)
        @layers&.begin_execution(@selection)
        @checkpoint_revision = @store.revision
        @selected_tests = @selection.selected
        @session.selected!(@selected_tests)
        apply_selection(options, @selected_tests)
        reasons = @selection.reasons_by_test.values.map { |items| items.first.split(":").first }.tally
        warn "Testmon: #{discovered.length - @selected_tests.length} cached, #{@selected_tests.length} selected (#{reasons.map { |reason, count| "#{count} #{reason}" }.join(", ")})."
        warn "Testmon: provider finalization requires end-of-run cache publication." unless @session.checkpoint_supported?

        install_process_worker_hooks if @process_parallel

        reporter = RuntimeReporter.new(self, @collector, @session, @store, @configuration)
        Minitest.reporter << reporter
        installed = true
        reporter
      ensure
        @store.close unless installed
      end

      def process_parallel?
        @process_parallel
      end

      def infrastructure_failure!(reason)
        @exit_state[:status] = 4 if @configuration.require_complete_cache
        if reason.to_s == "unsupported_parallelism"
          @exit_state[:status] = 4
        elsif !supervised? && (@configuration.require_complete_cache || @learning_stopped != "source_drift")
          accepted = @store.connected? ? checkpoint_progress.fetch("accepted_ids").length : 0
          if accepted.positive?
            warn "Testmon: #{accepted} checkpointed tests preserved; remaining evidence could not be safely published (#{reason})."
          else
            warn "Testmon cache unchanged: evidence could not be safely published (#{reason})."
          end
        end
        reason
      end

      def record_checkpoint(test_id, outcome, duplicate: false)
        reconnect_checkpoint_store
        if duplicate
          @checkpoint_revision = @store.invalidate_checkpoint(@run_id, test_id)
          stop_learning("duplicate_test_outcome")
          return
        end
        return if @learning_stopped || !@session.checkpoint_supported?
        if process_parallel?
          # Rails forks every worker before queuing tests; only workers need observers now.
          return stop_learning("provider_incomplete") unless @session.close_observers_for_worker!
          observations, diagnostics, identity = WorkerSpool.completion(
            directory: worker_spool_root, run_id: @run_id, test_id: test_id, outcome: outcome,
            context_signature: @snapshot.signature, base_revision: @selection.base_revision,
            worker_count: @worker_count
          )
          worker, pid, sequence = identity
          previous = @worker_sequences[worker]
          if previous && (previous[0] != pid || sequence != previous[1] + 1)
            raise PhaseError, "invalid_worker_completion_sequence"
          end
          raise PhaseError, "invalid_worker_completion_sequence" if !previous && sequence != 1
          @worker_sequences[worker] = [pid, sequence]
          observations.each { |item| @session.import_observation(item) }
          diagnostics.each { |reason| @session.incomplete(reason) }
          @session.import_executed(test_id)
          @checkpoint_worker_ids[test_id] = true
        end
        @pending_checkpoints[test_id] = outcome if outcome == :passed
        flush_checkpoints
      rescue => error
        stop_learning("provider_incomplete")
        warn "Testmon checkpoint unavailable: #{error.message}"
      end

      def flush_checkpoints(force: false)
        return if @learning_stopped || @pending_checkpoints.empty? || !@session.checkpoint_supported?
        started_at = monotonic_time
        return unless force || checkpoint_due?(started_at)
        reconnect_checkpoint_store
        return stop_learning("source_drift") unless @snapshot.source_stable?
        report = @session.checkpoint_report
        return stop_learning(report.diagnostics.first || "provider_incomplete") unless report.complete?
        snapshots = build_snapshots(@pending_checkpoints)
        return stop_learning("source_drift") unless @snapshot.source_stable?
        @checkpoint_revision = @store.checkpoint(run_id: @run_id, base_revision: @checkpoint_revision, snapshots: snapshots.values)
        @pending_checkpoints.clear
        @last_checkpoint_at = monotonic_time
        @checkpoint_cost = @last_checkpoint_at - started_at
        if @last_checkpoint_at - @last_progress_at >= CHECKPOINT_SECONDS
          warn "Testmon: #{checkpoint_progress.fetch("accepted_ids").length} tests saved."
          @last_progress_at = @last_checkpoint_at
        end
      rescue => error
        stop_learning("provider_incomplete")
        warn "Testmon checkpoint unavailable: #{error.message}"
      end

      def checkpoint_due?(now)
        elapsed = now - @last_checkpoint_at
        # Keep the initial checkpoint prompt, then amortize measured validation
        # and persistence cost. Final publication always forces pending work.
        interval = [@checkpoint_cost.to_f * (1.0 / CHECKPOINT_COST_RATIO - 1), CHECKPOINT_MAX_SECONDS].min
        elapsed >= interval && (@pending_checkpoints.size >= CHECKPOINT_TESTS || elapsed >= CHECKPOINT_SECONDS)
      end

      def checkpoint_progress
        @store.checkpoint_progress(@run_id)
      end

      def publish_layer
        @layers&.finish(@store, @selection, @snapshots)
      end

      def cache_summary
        progress = checkpoint_progress
        retries = @store.retries_for(@discovered).keys
        retained = (@snapshots.keys | @store.snapshots_for(@discovered).keys) - progress.fetch("accepted_ids") - retries
        warn "Testmon cache: #{progress.fetch("accepted_ids").length} checkpointed, #{retained.length} retained, #{retries.length} retry."
      end

      def stop_learning(reason)
        return if @learning_stopped
        @learning_stopped = reason.to_s
        @pending_checkpoints.clear
        reconnect_checkpoint_store
        @store.stop_learning(@run_id, reason)
        if reason.to_s == "source_drift"
          warn "Testmon: Files changed during this run. Cache learning paused; earlier checkpoints were preserved."
        else
          warn "Testmon: Cache learning paused (#{reason}); earlier checkpoints were preserved."
        end
      rescue Error, SQLite3::Exception
        nil
      end

      def build_snapshots(outcomes)
        recorded_at = Time.now.utc.iso8601(6)
        builder = (@snapshot_builder ||= SnapshotBuilder.new)
        outcomes.filter_map do |test_id, outcome|
          next unless outcome == :passed
          definition = @snapshot.test_definition_input(test_id)
          next unless definition
          snapshot = builder.call(
            test_id: test_id, current_inputs: @session.current_inputs,
            claimed_input_ids: @session.claimed_input_ids(test_id),
            test_definition_input: definition, recorded_at: recorded_at, run_id: @run_id, previous: @snapshots[test_id]
          )
          [test_id, snapshot]
        end.to_h
      end

      def evidence(report, outcomes, publication_reason: nil)
        accepted_valid = true
        snapshots = if @learning_stopped
          {}
        else
          accepted = checkpoint_progress.fetch("accepted_ids").to_h { |id| [id, true] }
          builder = (@snapshot_builder ||= SnapshotBuilder.new)
          outcomes.each do |test_id, outcome|
            next unless outcome == :passed && accepted.key?(test_id)
            definition = @snapshot.test_definition_input(test_id)
            if definition
              builder.validate!(current_inputs: @session.current_inputs,
                claimed_input_ids: @session.claimed_input_ids(test_id), test_definition_input: definition)
            else
              accepted_valid = false
            end
          end
          build_snapshots(outcomes.reject { |id, _outcome| accepted.key?(id) })
        end
        source_stable = @snapshot.source_stable?
        RunEvidence.new(
          run_id: @run_id,
          base_revision: @checkpoint_revision,
          report: report,
          selection: @selection,
          outcomes: outcomes,
          snapshots: snapshots,
          complete: report.complete? && !@learning_stopped && accepted_valid,
          source_stable: source_stable,
          final_suite_inputs: @session.current_inputs.select(&:suite?),
          publication_reason: (@learning_stopped && ((@learning_stopped == "source_drift") ? "source_drift" : "provider_incomplete")) || publication_reason
        )
      end

      def merge_worker_spools!
        return unless process_parallel?
        raise PhaseError, "only the original parent may merge worker evidence" unless Process.pid == @parent_pid
        reconnect_checkpoint_store
        merged = WorkerSpool.merge(
          directory: worker_spool_root,
          run_id: @run_id,
          worker_count: @worker_count,
          context_signature: @snapshot.signature,
          base_revision: @selection.base_revision,
          expected_tests: @selected_tests
        )
        merged.observations.each { |observation| @session.import_observation(observation) }
        merged.executed.each { |test_id| @session.import_executed(test_id) unless @checkpoint_worker_ids[test_id] }
        if merged.complete
          @session.incomplete(:worker_incomplete) unless discard_validated_worker_run!
        else
          @session.incomplete(:worker_incomplete)
        end
      end

      private

      def monotonic_time
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end

      def reconnect_checkpoint_store
        @store.reconnect! unless @store.connected?
      end

      def supervised?
        ENV.key?("MINITEST_TESTMON_RUN_ID")
      end

      def choose_selection
        Selector.new.call(
          discovered: @discovered,
          current_inputs: @current_inputs,
          snapshots: @snapshots,
          retries: @store.retries_for(@discovered),
          force: @force_full,
          base_revision: @store.revision,
          suite_input_ids: @suite_input_ids
        )
      end

      def retained_suite_input_ids(snapshots)
        context_input = @snapshot.current_inputs.find { |input| input.key == "$context" }
        return [].freeze unless context_input&.known?

        snapshots.values.filter_map do |snapshot|
          next unless snapshot.inputs.any? do |input|
            input.id == context_input.id && input.fingerprint == context_input.fingerprint
          end

          snapshot.inputs.select(&:suite?).map(&:id)
        end.flatten.uniq.sort_by(&:to_s).freeze
      end

      def focused_run?(options)
        files = Array(options[:test_files]).map(&:to_s).uniq.sort
        options[:include] || options[:exclude] ||
          (files.any? && files != @configuration.complete_suite_globs) ||
          ENV.key?("DEFAULT_TEST") || ENV.key?("DEFAULT_TEST_EXCLUDE")
      end

      def discovered_tests(options)
        Minitest::Runnable.runnables.flat_map do |klass|
          filters = if defined?(Rails::TestUnit::Runner)
            options.merge(include: Rails::TestUnit::Runner.compose_filter(klass, options[:include]))
          else
            options
          end
          klass.filter_runnable_methods(filters).map { |method| "#{klass}##{method}" }
        end.uniq.sort
      end

      def apply_selection(options, selected)
        exact = selected.map { |test_id| Regexp.escape(test_id) }
        if exact.empty?
          # Minitest treats an empty positive filter as a usage failure. A
          # universal exclusion represents the same empty intersection while
          # retaining a successful zero-test run.
          options[:include] = nil
          options[:exclude] = /.*/
        else
          options[:include] = "/\\A(?:#{exact.join("|")})\\z/"
          # Rails composes line filters with the positive filter using OR.
          # Exclude all other loaded tests so it cannot re-add cached tests.
          loaded = Minitest::Runnable.runnables.flat_map do |klass|
            klass.runnable_methods.map { |method| "#{klass}##{method}" }
          end
          omitted = (loaded - selected).map { |id| Regexp.escape(id) }
          options[:exclude] = Regexp.new("\\A(?:#{omitted.join("|")})\\z")
        end
      end

      def current_inputs
        return @native_source_inputs if @native_source_inputs
        return @snapshot.current_inputs if @snapshot.respond_to?(:current_inputs)

        @snapshot.context.artifacts.map do |artifact|
          Input.new(
            key: artifact.key,
            provider: artifact.provider,
            facet: artifact.facet,
            root: artifact.root,
            relative_path: artifact.relative_path,
            fingerprint: artifact.fingerprint,
            members: artifact.members,
            scope: artifact.scope
          )
        end
      end

      def promote_native_sources(locations)
        ids = {}
        matched = {}
        ruby_provider = @snapshot.registrations.find { |registration| registration.name.to_sym == :ruby }
        provider = ruby_provider&.provider
        definition = provider.definition if provider.respond_to?(:definition)
        provider_id = definition.id.to_s if definition.respond_to?(:id)
        @snapshot.context.artifacts.each do |artifact|
          # Ruby-source artifacts use :whole_file identity. Content artifacts
          # (including test definitions for the same path) use :content and are
          # not claimed by the explicit coverage_lines evidence recorded below.
          next unless artifact.provider.to_s == provider_id && artifact.identity == :whole_file && artifact.root && artifact.relative_path
          path = File.expand_path(artifact.relative_path, @snapshot.context.resolver.root(artifact.root))
          next unless locations.key?(path)
          ids[artifact.to_input.id] = true
          matched[path] = true
        end
        unless matched.length == locations.length
          @session.startup_incomplete(:provider_incomplete)
        end
        @native_source_inputs = current_inputs.map do |input|
          ids.key?(input.id) ? input.with(scope: :suite) : input
        end.freeze
        # Missing shared sources must select previously cached tests before any
        # execution, including sources newly added to the startup census.
        @suite_input_ids = (@suite_input_ids + ids.keys).uniq.sort_by(&:to_s).freeze
        locations.each do |path, line|
          @session.record(Observation.build(
            kind: :coverage_lines,
            path: path,
            operation: :native_source_shared,
            details: {lines: [line]}
          ).as_suite_evidence)
        end
      end

      def rails_executor
        return unless defined?(ActiveSupport::Testing::ParallelizeExecutor)

        executor = Minitest.parallel_executor
        executor if executor.is_a?(ActiveSupport::Testing::ParallelizeExecutor)
      end

      def reject_unsupported_parallelism!(discovered)
        return unless unsupported_parallelism?

        reject_parallelism!(discovered)
      end

      def reject_parallelism!(discovered)
        @selection = Selection.new(
          discovered: discovered,
          selected: [],
          reasons_by_test: {},
          base_revision: @store.revision
        )
        @store.start_execution(run_id: @run_id, selection: @selection)
        infrastructure_failure!(:unsupported_parallelism)
        write_rejected_report("unsupported_parallelism", discovered)
        @store.close
        raise UnsupportedParallelism,
          "unsupported_parallelism: parallel tests require active Rails process parallelization"
      end

      def unsupported_parallelism?
        return false if process_parallel?

        executor = rails_executor
        active_non_process_executor = executor &&
          executor.parallelize_with != :processes &&
          parallel_executor_will_run?(executor)
        active_non_process_executor || parallel_runnables?
      end

      def parallel_runnables?
        Minitest::Runnable.runnables.any? do |runnable|
          runnable.respond_to?(:run_order) && runnable.run_order == :parallel
        end
      end

      def rails_process_parallel?
        executor = rails_executor
        executor && executor.parallelize_with == :processes && parallel_executor_will_run?(executor)
      end

      def parallel_executor_will_run?(executor)
        return false unless executor.size.to_i > 1

        ENV["PARALLEL_WORKERS"] || rails_tests_count > executor.threshold.to_i
      end

      def rails_tests_count
        Minitest::Runnable.runnables.sum { |runnable| runnable.runnable_methods.size }
      end

      def install_process_worker_hooks
        parallelization = ActiveSupport::Testing::Parallelization
        parallelization.before_fork_hook { before_worker_fork! }
        parallelization.after_fork_hook { |worker_number| after_worker_fork!(worker_number) }
        parallelization.run_cleanup_hook { |_worker_number| complete_worker! }
      end

      def prepare_process_run
        @worker_count = rails_executor.size.to_i
      end

      def discard_validated_worker_run!
        WorkerSpool.discard_validated_run(
          project_root: @configuration.project_root,
          run_id: @run_id
        )
      rescue
        false
      end

      def before_worker_fork!
        raise PhaseError, "worker fork must originate in the lease-owning parent" unless Process.pid == @parent_pid
        @store.disconnect_for_fork!
      end

      def after_worker_fork!(worker_number)
        raise PhaseError, "worker inherited an open SQLite connection" if @store.connected?
        @worker_spool = WorkerSpool.new(
          directory: worker_spool_root,
          run_id: @run_id,
          worker_number: worker_number,
          context_signature: @snapshot.signature,
          base_revision: @selection.base_revision
        )
        @session.attach_spool(@worker_spool)
        @boundary_observer = TestBoundaryObserver.new(@session, @collector).start
      end

      # standard:disable Lint/RescueException
      def complete_worker!
        complete = true
        begin
          @boundary_observer&.close
        rescue
          complete = false
        end
        begin
          complete = false unless @session.close_observers_for_worker!
        rescue
          complete = false
        end
        @session.seal_worker!
        complete = !!@worker_spool&.complete! if complete
        safely_abort_worker_spool unless complete
        nil
      rescue Exception # Rails must always reach stop_worker after a cleanup failure.
        safely_seal_worker_session
        safely_abort_worker_spool
        nil
      end

      def safely_seal_worker_session
        @session&.seal_worker!
      rescue Exception
        nil
      end

      def safely_abort_worker_spool
        @worker_spool&.abort
      rescue Exception
        nil
      end
      # standard:enable Lint/RescueException

      def worker_spool_root
        File.join(@configuration.project_root, "tmp/minitest-testmon/workers")
      end

      def write_rejected_report(reason, discovered)
        selected = @selection ? @selection.selected : []
        if @session
          @session.selected!(selected)
          report = @session.finalize.with_generation(@store.revision).unpublished(reason)
        else
          report = DiscoveryReport.new(
            generation: @store.revision,
            context_signature: @snapshot.signature,
            mode: :run,
            bundles: @snapshot.registrations.map { |item| "#{item.name}@#{item.version}" },
            tests: {discovered: discovered, selected: selected, executed: []},
            artifacts: @snapshot.context.artifacts,
            dependencies: @snapshot.context.dependencies,
            diagnostics: @snapshot.context.diagnostics,
            publication: {published: false, reason: reason},
            resolver: @snapshot.context.resolver
          )
        end
        @store.publish(RunEvidence.new(
          run_id: @run_id,
          base_revision: @selection&.base_revision,
          report: report,
          selection: @selection,
          outcomes: {},
          snapshots: {},
          complete: false,
          source_stable: false,
          publication_reason: reason
        ))
      rescue Error, SQLite3::Exception, SystemCallError
        nil
      end
    end

    class RuntimeReporter < Minitest::AbstractReporter
      def initialize(runtime, collector, session, store, configuration)
        super()
        @runtime = runtime
        @collector = collector
        @session = session
        @store = store
        @configuration = configuration
        @outcomes = {}
        @outcome_counts = Hash.new(0)
      end

      def prerecord(klass, name)
        test_id = "#{klass}##{name}"
        runnable = Minitest::Runnable.runnables.find { |candidate| candidate.to_s == klass.to_s }
        unless @runtime.process_parallel?
          @collector.begin_test(test_id)
          test = runnable&.new(name)
          @session.test_started(test) if test
        end
      end

      def record(result)
        test_id = "#{result.klass}##{result.name}"
        unless @runtime.process_parallel?
          @collector.finish_test(test_id)
          @session.executed(test_id)
        end
        @outcome_counts[test_id] += 1
        @session.incomplete(:duplicate_test_outcome) if @outcome_counts[test_id] > 1
        @outcomes[test_id] = if result.passed? && !result.skipped?
          :passed
        else
          (result.skipped? ? :skipped : :failed)
        end
        @runtime.record_checkpoint(test_id, @outcomes[test_id], duplicate: @outcome_counts[test_id] > 1)
      end

      def report
        @runtime.flush_checkpoints(force: true)
        @runtime.merge_worker_spools!
        report = @session.finalize
        evidence = @runtime.evidence(report, @outcomes)
        published = @store.publish(evidence)
        @runtime.publish_layer if published.ready?
        @runtime.cache_summary
        @runtime.infrastructure_failure!(published.publication[:reason]) if !published.publication[:published] &&
          published.publication[:reason] != "test_failure"
      rescue => error
        @runtime.infrastructure_failure!(:provider_incomplete)
        warn error.message
      ensure
        close_store(preserving: $!)
      end

      private

      # standard:disable Lint/RescueException
      def close_store(preserving:)
        cleanup_error = nil
        begin
          @store.reconnect! if @runtime.process_parallel? && !@store.connected? && Process.pid == @runtime.instance_variable_get(:@parent_pid)
          @store.release_lease! if @store.connected?
        rescue Exception => error
          cleanup_error = error
        ensure
          begin
            @store.close
          rescue Exception => error
            cleanup_error ||= error
          end
        end
        raise cleanup_error if cleanup_error && !preserving
      end
      # standard:enable Lint/RescueException
    end
  end
end
