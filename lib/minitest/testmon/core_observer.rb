# frozen_string_literal: true

module Minitest
  module Testmon
    class CoreObserver
      attr_reader :native_source_locations
      DIRECT_READS = %i[read binread readlines foreach].freeze
      INSTANCE_READS = %i[read readpartial sysread each_line gets readline readlines].freeze
      FILE_CALLS = (DIRECT_READS + INSTANCE_READS + [:load]).to_h { |name| [name, true] }.freeze
      CONSTANT_REFERENCE = /\b[A-Z][A-Z0-9_]*(?:::[A-Z][A-Z0-9_]*)*\b/
      MODULE_METHOD_ENUMERATORS = %i[
        public_instance_methods
        protected_instance_methods
        private_instance_methods
      ].map { |name| Module.instance_method(name) }.freeze
      MODULE_METHOD_LOOKUP = Module.instance_method(:instance_method)

      def initialize(
        session,
        resolver:,
        allowed_roots: [:project],
        ruby_paths: nil,
        ruby_path_policy: nil,
        unhookable_ruby_paths: [],
        test_only: false,
        observe_files: true,
        boundary_tracker: nil
      )
        @session = session
        @resolver = resolver
        @allowed_roots = Array(allowed_roots).map(&:to_sym).freeze
        @ruby_locator_cache = {}
        @ruby_path_allowance = {}
        @ruby_paths = index_ruby_paths(ruby_paths) if ruby_paths
        @ruby_path_policy = ruby_path_policy
        @unhookable_ruby_paths = Array(unhookable_ruby_paths).to_h do |path|
          [File.expand_path(path), true]
        end.freeze
        @test_only = test_only
        @observe_files = observe_files
        @boundary_tracker = boundary_tracker
        @closed = false
        @tracked_files = ObjectSpace::WeakMap.new
        @pending_loads = {}
        @unattributed_execution = {}
        @ruby_execution = {}
        @native_execution_gate = {}
        @compiled_execution = {}
        @native_source_locations = {}
        @source_lines = {}
        @constant_reference_plans = {}
      end

      def start
        unless defined?(RubyVM::InstructionSequence) && RubyVM::InstructionSequence.respond_to?(:of)
          raise ObserverUnavailable, "targeted Ruby instruction-sequence tracing is unavailable"
        end

        events = %i[script_compiled]
        events.concat(%i[c_call c_return]) if @observe_files
        @trace = TracePointFactory.build(events, c_call: FILE_CALLS, c_return: {load: true, initialize: File}) { |event| observe(event) }
        @trace.enable
        DirectFileReads.subscribe(self)
        DirectoryListings.subscribe(self)
        install_existing_project_targets
        # This is the same startup-only inventory as the native method index it
        # replaces. Script compilation continues to install Ruby targets below.
        @native_source_locations.freeze
        self
      rescue
        close
        raise
      end

      def close
        return if @closed
        @closed = true
        DirectFileReads.unsubscribe(self)
        DirectoryListings.unsubscribe(self)
        @trace&.disable
        @target_traces&.each_value(&:disable)
      end

      def direct_read_callsite?(location)
        return false if @closed || (@test_only && !ExecutionContext.current_test)
        if @ruby_path_policy
          return !!@ruby_path_policy.project_locator(location.absolute_path || location.path)
        end
        locator = @resolver.resolve(location.absolute_path || location.path)
        locator.root == :project && !nested_testmon_path?(locator.absolute_path)
      rescue PathError
        false
      end

      # Listings outside a test, outside the project's roots, or in shared
      # evidence carry no per-test dependency, so they are not recorded.
      def record_directory_listing(directory, recursive)
        return if @closed
        test_id = ExecutionContext.current_test
        return unless test_id
        return if ExecutionContext.evidence_scope == :suite

        locator = @resolver.resolve(directory)
        return unless @allowed_roots.include?(locator.root)
        return if nested_testmon_path?(locator.absolute_path)

        safe_record(Observation.build(
          kind: :directory_list,
          path: locator.absolute_path,
          operation: recursive ? :recursive : :children,
          test_id: test_id,
          details: {"directory" => locator.key, "recursive" => recursive}
        ))
      rescue PathError
        nil
      end

      def record_direct_read(path, operation, location, receiver)
        locator = @resolver.resolve(path)
        return if !@observe_files && !ruby_locator(path)
        return if nested_testmon_path?(locator.absolute_path)

        reason = if !@allowed_roots.include?(locator.root)
          :outside_root
        elsif !File.exist?(path)
          :nonexistent
        elsif !File.file?(path)
          :non_regular
        end
        safe_record(Observation.build(
          kind: :file_read,
          path: locator.absolute_path,
          operation: operation,
          test_id: ExecutionContext.current_test,
          callsite: {path: @resolver.resolve(location.absolute_path || location.path).key, line: location.lineno, owner: receiver.name},
          exists_at_observation: File.exist?(path),
          reason: reason,
          details: {path_argument: true}
        ))
      rescue PathError
        if @observe_files
          safe_record(Observation.build(kind: :file_read, operation: operation,
            path: File.expand_path(path),
            callsite: {path: location.absolute_path || location.path, line: location.lineno, owner: receiver.name},
            exists_at_observation: File.exist?(path),
            details: {path_argument: true},
            test_id: ExecutionContext.current_test, reason: :outside_root))
        end
      rescue => error
        @session.incomplete(:provider_incomplete)
        safe_record(Observation.build(kind: :provider_error, operation: operation,
          test_id: ExecutionContext.current_test, reason: :provider_incomplete,
          details: {error: error.class.name}))
      end

      private

      def observe(event, ruby_source: nil)
        event_kind = event.event
        # Most native events cannot produce an observation. Reject them before
        # looking up attribution or receiver identity on this per-call path.
        if event_kind == :c_call
          method_name = event.method_id
          return unless FILE_CALLS.key?(method_name)
        elsif event_kind == :c_return
          method_name = event.method_id
          return unless method_name == :load || method_name == :initialize
        end
        if event_kind == :script_compiled
          observe_script(event)
          return
        end
        if @test_only && ExecutionContext.current_test.nil?
          observe_unattributed_execution(event, ruby_source:)
          return
        end
        case event_kind
        when :call, :b_call
          observe_ruby_execution(event, ruby_source:)
        when :line
          observe_ruby_execution(event, ruby_source:)
          observe_constant_reads(event, ruby_source:)
        when :c_call
          observe_c_call(event)
        when :c_return
          observe_c_return(event)
        end
      rescue => error
        safe_record(Observation.build(
          kind: :provider_error,
          operation: event.event,
          test_id: ExecutionContext.current_test,
          reason: :provider_incomplete,
          details: {error: error.class.name}
        ))
      end

      def observe_unattributed_execution(event, ruby_source: nil)
        return unless @boundary_tracker&.boundary_active?
        return unless RUBY_TARGET_TRACE_EVENTS.include?(event.event)
        locator = ruby_source || ruby_locator(event.path)
        return unless locator

        record_unattributed_execution(event, locator)
      end

      def record_unattributed_execution(event, locator)
        key = [Thread.current.object_id, locator.absolute_path]
        return if @unattributed_execution[key]
        @unattributed_execution[key] = true
        @session.incomplete(:ambiguous_context)
        safe_record(Observation.build(
          kind: :coverage_lines,
          provider: :"ruby@1",
          path: locator.absolute_path,
          operation: :unattributed_thread,
          scope: :suite,
          reason: :ambiguous_context,
          exists_at_observation: true,
          details: {thread: Thread.current.object_id, line: event.lineno}
        ))
      end

      def observe_script(event)
        iseq = event.instruction_sequence
        path = iseq.absolute_path || iseq.path
        if (generation = phlex_generation(path))
          locator = ruby_locator(generation.path)
          install_target(iseq, locator:) if locator
          return
        end
        locator = ruby_locator(path)
        return unless locator
        if @test_only && ExecutionContext.current_test.nil? && @boundary_tracker&.boundary_active?
          record_unattributed_execution(event, locator)
        end
        install_target(iseq)
        pending_load = @pending_loads.delete(Thread.current)
        operation = pending_load ? :load : :script_compiled
        safe_record(build_observation(:ruby_script, locator.absolute_path, operation, event))
      end

      def observe_ruby_execution(event, ruby_source: nil)
        if event.event == :call && event.method_id == :require
          event_binding = event.binding
          return unless event_binding
          parameter = event.parameters.find { |kind, _name| %i[req opt].include?(kind) }
          return unless parameter&.last
          requested = event_binding.local_variable_get(parameter.last)
          path = resolve_feature(requested)
          locator = ruby_locator(path)
          return unless locator
          safe_record(build_observation(:ruby_require, locator.absolute_path, :require, event))
          return
        end

        test_id = ExecutionContext.current_test
        return unless test_id
        locator = ruby_source || ruby_locator(event.path)
        return unless locator
        record_ruby_execution(
          locator.absolute_path,
          event,
          line: event.lineno,
          operation: :"tracepoint_#{event.event}"
        )
      rescue NameError, TypeError
        nil
      end

      def record_ruby_execution(path, event, line:, operation:)
        test_id = ExecutionContext.current_test
        return unless test_id
        key = [test_id, ExecutionContext.evidence_scope, path]
        return if @ruby_execution[key]
        recorded = safe_record(Observation.build(
          kind: :coverage_lines,
          path: path,
          operation: operation,
          test_id: test_id,
          exists_at_observation: true,
          details: {
            lines: [Integer(line)],
            event: event.event.to_s,
            method_id: event.method_id&.to_s
          }.compact
        ))
        if recorded
          @ruby_execution[key] = true
          scopes = (@native_execution_gate[test_id] ||= {})
          (scopes[ExecutionContext.evidence_scope] ||= {})[path] = true
        end
      end

      def target_constant_lines(locator)
        return unless locator
        constant_reference_plan(locator.absolute_path).first
      rescue SystemCallError, ArgumentError
        nil
      end

      def observe_compiled_execution(event, locator, generation)
        path = locator.absolute_path
        key = [ExecutionContext.current_test, ExecutionContext.evidence_scope, path]
        return if @compiled_execution[key]
        record_ruby_execution(path, event, line: generation.lines[event.lineno] || 1, operation: :compiled_execution)
        # One emitted append can fold several source lines into a literal.
        # Include every constant reference in the original file once per test.
        record_constant_reads(locator, constant_reference_plan(path).last.flatten(1).uniq, speculative: true)
        @compiled_execution[key] = true
        scopes = (@native_execution_gate[ExecutionContext.current_test] ||= {})
        (scopes[ExecutionContext.evidence_scope] ||= {})[event.path] = true
      end

      def observe_constant_reads(event, ruby_source: nil)
        test_id = ExecutionContext.current_test
        return unless test_id
        callsite_locator = ruby_source || ruby_locator(event.path)
        return unless callsite_locator
        references = constant_reference_plan(callsite_locator.absolute_path).last[event.lineno.to_i - 1]
        return unless references

        record_constant_reads(callsite_locator, references)
      end

      def record_constant_reads(callsite_locator, references, speculative: false)
        test_id = ExecutionContext.current_test
        references.each do |constant_name, parts|
          location = constant_source_location(parts, speculative:)
          next unless location
          source_locator = ruby_locator(location[0])
          next unless source_locator
          next if source_locator.absolute_path == callsite_locator.absolute_path
          safe_record(Observation.build(
            kind: :coverage_lines,
            provider: :"ruby@1",
            path: source_locator.absolute_path,
            operation: :constant_read,
            test_id: test_id,
            exists_at_observation: true,
            details: {lines: [Integer(location[1])], constant: constant_name}
          ))
        end
      rescue NameError, TypeError, ArgumentError, SystemCallError
        nil
      end

      def source_lines(path)
        @source_lines[path] ||= File.binread(path).lines
      end

      def constant_reference_plan(path)
        @constant_reference_plans[path] ||= begin
          constant_lines = {}
          references = source_lines(path).each_with_index.map do |line, index|
            parsed = line.scan(CONSTANT_REFERENCE).uniq.map do |name|
              [name.freeze, name.split("::").map(&:freeze).freeze].freeze
            end.freeze
            constant_lines[index + 1] = true unless parsed.empty?
            parsed
          end.freeze
          [constant_lines.freeze, references].freeze
        end
      end

      def constant_source_location(parts, speculative:)
        owner = Object
        parts.each_with_index do |part, index|
          break unless owner.is_a?(Module) && owner.const_defined?(part, false)
          location = owner.const_source_location(part, false)
          return location if index == parts.length - 1
          return location if speculative && owner.autoload?(part, false)
          owner = owner.const_get(part, false)
        end
        nil
      end

      def observe_c_call(event)
        return if DirectFileReads.wrapper_call?(event)
        receiver = event.self
        if event.method_id == :load && TraceOwner.label(event.defined_class).to_s.include?("Kernel")
          @pending_loads[Thread.current] = true
          return
        end

        return unless @observe_files

        if File === receiver && INSTANCE_READS.include?(event.method_id)
          return unless @tracked_files.key?(receiver)
          path = receiver.path
          locator = project_locator(path)
          safe_record(build_observation(:file_read, locator.absolute_path, event.method_id, event)) if locator
          return
        end

        return unless ObjectIdentity.equal?(receiver, File) || ObjectIdentity.equal?(receiver, IO)
        return unless DIRECT_READS.include?(event.method_id)
        return unless project_callsite?(event.path)
        safe_record(Observation.build(
          kind: :file_read,
          operation: event.method_id,
          test_id: ExecutionContext.current_test,
          callsite: callsite(event),
          reason: :opaque_c_call,
          details: {receiver: receiver.name}
        ))
      end

      def observe_c_return(event)
        if event.method_id == :load && TraceOwner.label(event.defined_class).to_s.include?("Kernel")
          @pending_loads.delete(Thread.current)
          return
        end
        return unless event.method_id == :initialize && File === event.self
        return unless project_callsite?(event.path)
        path = event.self.path
        locator = project_locator(path)
        return unless locator
        @tracked_files[event.self] = true
        safe_record(Observation.build(
          kind: :file_open,
          path: locator.absolute_path,
          operation: :"File.open",
          test_id: ExecutionContext.current_test,
          callsite: callsite(event),
          exists_at_observation: File.exist?(locator.absolute_path),
          reason: :conservative_file_construction
        ))
      rescue IOError
        nil
      end

      def build_observation(kind, path, operation, event)
        Observation.build(
          kind: kind,
          path: path,
          operation: operation,
          test_id: ExecutionContext.current_test,
          callsite: callsite(event),
          exists_at_observation: File.exist?(path)
        )
      end

      def safe_record(observation)
        return if @closed
        @session.record(observation)
        true
      rescue PhaseError
        nil
      end

      def project_locator(path)
        return unless path.respond_to?(:to_path) || path.respond_to?(:to_str)
        path = path.to_path if path.respond_to?(:to_path)
        path = path.to_str if path.respond_to?(:to_str)
        return if path.start_with?("(") || !File.exist?(path)
        locator = @resolver.resolve(path)
        return unless @allowed_roots.include?(locator.root)
        return if nested_testmon_path?(locator.absolute_path)
        locator
      rescue PathError, ArgumentError, TypeError
        nil
      end

      def project_callsite?(path)
        !ruby_locator(path).nil?
      end

      def nested_testmon_path?(path)
        project_root = @resolver.root(:project)
        project_root != Testmon::GEM_ROOT &&
          Testmon::GEM_ROOT.start_with?("#{project_root}#{File::SEPARATOR}") &&
          (path == Testmon::GEM_ROOT || path.start_with?("#{Testmon::GEM_ROOT}#{File::SEPARATOR}"))
      rescue KeyError
        false
      end

      def ruby_locator(path)
        return @ruby_path_policy.locator(path) if @ruby_path_policy && !@ruby_paths
        return project_locator(path) unless @ruby_paths
        return unless path.respond_to?(:to_path) || path.respond_to?(:to_str)
        path = path.to_path if path.respond_to?(:to_path)
        path = path.to_str if path.respond_to?(:to_str)
        return if path.start_with?("(")
        expanded = File.expand_path(path)
        return @ruby_locator_cache[expanded] if @ruby_locator_cache.key?(expanded)
        return if @ruby_path_allowance[expanded] == false

        locator = project_locator(expanded)
        allowed = locator && @ruby_paths.key?(locator.absolute_path)
        @ruby_path_allowance[expanded] = !!allowed
        @ruby_locator_cache[expanded] = locator if allowed
        locator if allowed
      rescue ArgumentError, TypeError
        nil
      end

      def index_ruby_paths(paths)
        Array(paths).each_with_object({}) do |path, index|
          expanded = File.expand_path(path)
          locator = project_locator(expanded)
          next unless locator
          index[expanded] = true
          index[locator.absolute_path] = true
          @ruby_locator_cache[expanded] = locator
          @ruby_locator_cache[locator.absolute_path] = locator
        end.freeze
      end

      # Phlex registers each generation before eval. Keep the mapping with
      # the trace so a reload cannot change the identity of running code.
      def phlex_generation(path)
        return unless defined?(::Phlex) && ::Phlex.respond_to?(:__compiled_source_maps__)
        ::Phlex.__compiled_source_maps__[path]
      end

      def install_existing_project_targets
        @target_traces = {}
        return unless @ruby_paths

        locations = {}

        ObjectSpace.each_object(Module) do |owner|
          method_names = MODULE_METHOD_ENUMERATORS.reduce([]) do |names, enumerator|
            names | enumerator.bind_call(owner, false)
          end
          method_names.each do |method_name|
            method = MODULE_METHOD_LOOKUP.bind_call(owner, method_name)
            location = method.source_location
            path = location&.first
            next unless path
            locator = locations.fetch(path) { locations[path] = ruby_locator(phlex_generation(path)&.path || path) }
            next unless locator
            iseq = RubyVM::InstructionSequence.of(method)
            if iseq
              install_target(iseq, locator:)
            else
              @native_source_locations[locator.absolute_path] ||= Integer(location[1])
            end
          rescue NameError, TypeError
            next
          end
        end
        ObjectSpace.each_object(Proc) do |block|
          path = block.source_location&.first
          next unless path
          locator = locations.fetch(path) { locations[path] = ruby_locator(phlex_generation(path)&.path || path) }
          next unless locator
          install_target(RubyVM::InstructionSequence.of(block), locator:)
        rescue TypeError
          next
        end
      end

      def install_target(iseq, locator: nil)
        return unless iseq
        return if iseq.respond_to?(:trace_points) && iseq.trace_points.empty?
        locator ||= ruby_locator(iseq.absolute_path || iseq.path)
        return if @unhookable_ruby_paths.key?(locator&.absolute_path)
        @target_traces ||= {}
        return if @target_traces.key?(iseq)

        # A loaded ISeq keeps its source identity even when the lexical path is
        # later reloaded or a symlink is retargeted. Live reads still resolve.
        source_path = iseq.path
        absolute_path = iseq.absolute_path
        generation = phlex_generation(source_path)
        trace = TracePointFactory.build_target(
          source_paths: [source_path, absolute_path].compact.freeze,
          source: generation ? source_path : locator&.absolute_path,
          constant_lines: generation ? {} : target_constant_lines(locator),
          recorded: @native_execution_gate
        ) do |event|
          source = (event.path == source_path || event.path == absolute_path) ? locator : nil
          if generation && source && ExecutionContext.current_test
            observe_compiled_execution(event, source, generation)
          else
            observe(event, ruby_source: source)
          end
        end
        trace.enable(target: iseq)
        trace_enabled = true
        @target_traces[iseq] = trace
      rescue ArgumentError, RuntimeError => error
        trace.disable if trace_enabled
        @session.startup_incomplete(:trace_capability_changed) if @session.respond_to?(:startup_incomplete)
        @session.incomplete(:trace_capability_changed) unless @session.respond_to?(:startup_incomplete)
        safe_record(Observation.build(
          kind: :provider_error,
          provider: :"ruby@1",
          path: target_source_path(iseq),
          operation: :target_trace,
          reason: :provider_incomplete,
          details: {
            error: error.class.name,
            label: iseq.label.to_s,
            trace_points: iseq.trace_points.map { |line, event| [line, event.to_s] }
          }
        ))
        nil
      end

      def target_source_path(iseq)
        path = iseq.absolute_path || iseq.path
        ruby_locator(path)&.absolute_path
      rescue ArgumentError, TypeError
        nil
      end

      def ruby_path_allowed?(path)
        path && !ruby_locator(path).nil?
      end

      def callsite(event)
        locator = project_locator(event.path)
        path = locator ? locator.key : event.path
        {path: path, line: event.lineno, owner: TraceOwner.label(event.defined_class)}
      end

      def resolve_feature(feature)
        value = feature.to_path if feature.respond_to?(:to_path)
        value ||= feature.to_s
        candidates = [value, "#{value}.rb"]
        return candidates.find { |candidate| File.file?(candidate) } if Pathname(value).absolute?
        $LOAD_PATH.each do |load_path|
          candidate = candidates.find { |entry| File.file?(File.join(load_path, entry)) }
          return File.join(load_path, candidate) if candidate
        end
        candidates.find { |entry| File.file?(File.expand_path(entry)) }
      end
    end
  end
end
