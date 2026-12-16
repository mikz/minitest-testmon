# frozen_string_literal: true

require_relative "test_helper"

class RuntimeTest < TestmonTestCase
  def test_parent_observer_shutdown_failure_stops_checkpoint_learning
    with_project do |project|
      configuration = Minitest::Testmon::Configuration.new(cwd: project)
      runtime = Minitest::Testmon::Runtime.new(configuration: configuration,
        registry: Minitest::Testmon::ProviderRegistry.new)
      store = runtime.instance_variable_get(:@store)
      run_id = runtime.instance_variable_get(:@run_id)
      session = runtime.instance_variable_get(:@snapshot).observe
      observer = Object.new
      observer.define_singleton_method(:close) { raise IOError, "forced shutdown failure" }
      session.attach_observer(observer)
      runtime.instance_variable_set(:@session, session)
      runtime.instance_variable_set(:@process_parallel, true)
      selection = Minitest::Testmon::Selection.new(discovered: ["Example#test"], selected: ["Example#test"],
        reasons_by_test: {"Example#test" => ["no_trace"]}, base_revision: nil)
      store.acquire_lease!(run_id: run_id)
      store.start_execution(run_id: run_id, selection: selection)

      _stdout, stderr = capture_io { runtime.record_checkpoint("Example#test", :passed) }

      assert_includes stderr, "Cache learning paused (provider_incomplete)"
      assert_equal "provider_incomplete", store.checkpoint_progress(run_id).fetch("stop_reason")
      assert_empty store.snapshots_for(["Example#test"])
      refute session.finalize.complete?
    ensure
      store&.close
    end
  end

  def test_snapshot_builder_reuses_catalog_until_immutable_inputs_change
    fingerprint = Minitest::Testmon::Fingerprint.known("digest")
    definition = Minitest::Testmon::Input.new(key: "test", provider: "test", facet: "content", fingerprint: fingerprint)
    inputs = [definition].freeze
    session = Struct.new(:current_inputs) do
      def claimed_input_ids(_test_id) = []
    end.new(inputs)
    snapshot = Object.new
    snapshot.define_singleton_method(:test_definition_input) { |_test_id| definition }
    builder_class = Class.new(Minitest::Testmon::SnapshotBuilder) do
      attr_reader :index_builds

      private

      def index_inputs(inputs)
        @index_builds = @index_builds.to_i + 1 unless inputs.frozen? && inputs.equal?(@indexed_inputs)
        super
      end
    end
    builder = builder_class.new
    runtime = Minitest::Testmon::Runtime.allocate
    runtime.instance_variable_set(:@snapshot, snapshot)
    runtime.instance_variable_set(:@session, session)
    runtime.instance_variable_set(:@run_id, "run")
    runtime.instance_variable_set(:@snapshots, {})
    runtime.instance_variable_set(:@snapshot_builder, builder)
    outcomes = {"Example#test" => :passed}
    first = runtime.build_snapshots(outcomes)
    second = runtime.build_snapshots(outcomes)
    assert_equal 1, builder.index_builds
    assert_equal first.fetch("Example#test").inputs, second.fetch("Example#test").inputs

    shared = definition.with(key: "shared", scope: :suite)
    session.current_inputs = [definition, shared].freeze
    updated = runtime.build_snapshots(outcomes)
    assert_equal 2, builder.index_builds
    assert_includes updated.fetch("Example#test").inputs, shared
  end

  def test_checkpoint_cadence_preserves_initial_progress_and_amortizes_expensive_batches
    runtime = Minitest::Testmon::Runtime.allocate
    runtime.instance_variable_set(:@last_checkpoint_at, 0.0)
    runtime.instance_variable_set(:@pending_checkpoints, 25.times.to_h { |id| [id, :passed] })
    runtime.instance_variable_set(:@checkpoint_cost, 0.0)
    assert runtime.checkpoint_due?(0.1), "first batch must remain available promptly"

    runtime.instance_variable_set(:@checkpoint_cost, 0.5)
    refute runtime.checkpoint_due?(5.0), "another batch must not spend 10% of elapsed time checkpointing"
    assert runtime.checkpoint_due?(9.5)

    runtime.instance_variable_set(:@checkpoint_cost, 10.0)
    refute runtime.checkpoint_due?(29.0)
    assert runtime.checkpoint_due?(30.0), "slow validation must not postpone progress indefinitely"
  end

  def test_sparse_results_checkpoint_at_the_time_boundary
    runtime = Minitest::Testmon::Runtime.allocate
    runtime.instance_variable_set(:@last_checkpoint_at, 10.0)
    runtime.instance_variable_set(:@checkpoint_cost, 0.01)
    runtime.instance_variable_set(:@pending_checkpoints, {"one" => :passed})
    refute runtime.checkpoint_due?(14.9)
    assert runtime.checkpoint_due?(15.0)
  end

  def test_setup_failure_closes_the_store_so_the_next_run_can_acquire_the_lease
    with_project do |project|
      configuration = Minitest::Testmon::Configuration.new(cwd: project)
      runtime = Minitest::Testmon::Runtime.new(
        configuration: configuration,
        registry: Minitest::Testmon::ProviderRegistry.new
      )
      test_id = "ExampleTest#test_value"
      runtime.define_singleton_method(:discovered_tests) { |_options| [test_id] }
      runtime.define_singleton_method(:apply_selection) { |_options, _selected| raise "setup failure" }

      error = assert_raises(RuntimeError) do
        runtime.install(minitest_testmon_exit_state: {status: 0})
      end
      assert_equal "setup failure", error.message

      replacement = Minitest::Testmon::Store.new(configuration.database_path)
      assert replacement.acquire_lease!(run_id: "after-failure")
      receipt = replacement.runs(limit: 1).fetch(0)
      assert_equal "abandoned", receipt.fetch("state")
      assert_equal "worker_incomplete", receipt.fetch("publication_reason")
      assert_equal :running, replacement.retries_for([test_id]).fetch(test_id).outcome
    ensure
      runtime&.instance_variable_get(:@session)&.close_observers_for_worker!
      replacement&.close
      runtime&.instance_variable_get(:@store)&.close
    end
  end

  def test_final_evidence_validates_late_inputs_for_accepted_tests_without_rebuilding
    with_project do |project|
      id = "Accepted#test"
      definition = Minitest::Testmon::Input.new(key: "test", provider: "test", facet: "content",
        fingerprint: Minitest::Testmon::Fingerprint.known("v1"))
      session = Struct.new(:current_inputs, :claims) do
        def claimed_input_ids(_test_id) = claims
      end.new([definition].freeze, [])
      provider_snapshot = Struct.new(:definition) do
        def test_definition_input(_test_id) = definition
        def source_stable? = true
      end.new(definition)
      builder = Class.new(Minitest::Testmon::SnapshotBuilder) do
        attr_reader :builds
        def call(**arguments)
          @builds = @builds.to_i + 1
          super
        end
      end.new
      store = Minitest::Testmon::Store.new(File.join(project, "state.sqlite3"))
      selection = Minitest::Testmon::Selection.new(discovered: [id], selected: [id], reasons_by_test: {id => ["no_trace"]}, base_revision: nil)
      runtime = Minitest::Testmon::Runtime.allocate
      {store: store, session: session, snapshot: provider_snapshot, snapshot_builder: builder, snapshots: {},
       run_id: "accepted", selection: selection}.each { |key, value| runtime.instance_variable_set(:"@#{key}", value) }
      store.acquire_lease!(run_id: "accepted")
      store.start_execution(run_id: "accepted", selection: selection)
      snapshots = runtime.build_snapshots(id => :passed)
      revision = store.checkpoint(run_id: "accepted", base_revision: nil, snapshots: snapshots.values)
      runtime.instance_variable_set(:@checkpoint_revision, revision)
      report = Struct.new(:complete?).new(true)
      evidence = runtime.evidence(report, {id => :passed})
      assert evidence.complete
      assert_empty evidence.snapshots
      assert_equal 1, builder.builds

      shared = definition.with(key: "shared", scope: :suite)
      session.current_inputs = [definition, shared].freeze
      final = runtime.evidence(report, {id => :passed})
      assert_equal [shared], final.final_suite_inputs
      assert final.final_suite_inputs.frozen?
      assert_empty final.snapshots

      late = definition.with(key: "late", scope: :suite, fingerprint: nil)
      session.current_inputs = [definition, late].freeze
      error = assert_raises(ArgumentError) { runtime.evidence(report, {id => :passed}) }
      assert_match(/cannot publish unknown inputs/, error.message)
      session.current_inputs = [definition].freeze
      session.claims = [late.id]
      error = assert_raises(ArgumentError) { runtime.evidence(report, {id => :passed}) }
      assert_match(/claimed inputs are absent/, error.message)
      session.claims = []
      session.current_inputs = [definition, definition].freeze
      assert_raises(ArgumentError) { runtime.evidence(report, {id => :passed}) }
      session.current_inputs = [definition].freeze
      provider_snapshot.definition = nil
      refute runtime.evidence(report, {id => :passed}).complete
      assert_equal 1, builder.builds
      assert_equal [id], store.snapshots_for([id]).keys
    ensure
      store&.close
    end
  end
end
