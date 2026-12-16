# frozen_string_literal: true

require "json"
require "zlib"
require "fileutils"
require "securerandom"

module Minitest
  module Testmon
    # Layers carry test evidence, never SQLite leases, reports or live journals.
    # An index into the shared dictionary identifies a complete input, including
    # its scope. Two jobs can observe the same file at different scopes.
    class Layer
      VERSION = 1
      MAX_BYTES = 64 * 1024 * 1024
      Invalid = Class.new(ArgumentError)

      def self.encode(context, snapshots, retries)
        dictionary = {}
        traces = snapshots.transform_values do |snapshot|
          snapshot.inputs.map { |input| dictionary[input] ||= dictionary.size }
        end
        rows = dictionary.keys.map do |input|
          [input.provider, input.key, input.facet, input.root, input.relative_path,
            input.fingerprint.digest, input.scope.to_s, input.fingerprint.state.to_s]
        end
        JSON.generate([VERSION, context, rows, traces, retries])
      end

      def initialize(path, context)
        json = Zlib::GzipReader.open(path) { |io| io.read(MAX_BYTES + 1) }
        raise Invalid, "invalid layer size" if !json || json.bytesize > MAX_BYTES
        value = JSON.parse(json)
        raise Invalid, "invalid envelope" unless value.is_a?(Array) && value.size == 5
        version, signature, rows, @traces, @retries = value
        raise Invalid, "unsupported format" unless version == VERSION
        @compatible = signature == context
        return unless @compatible
        raise Invalid, "invalid dictionary" unless rows.is_a?(Array)
        raise Invalid, "invalid test map" unless @traces.is_a?(Hash) && @retries.is_a?(Array) && @retries.all?(String)
        @dictionary = rows.map { |row| decode(row) }
        @origin = File.basename(path)
      end

      def each(discovered, snapshot)
        return unless @compatible
        @retries.each { |id| yield id, nil if discovered.key?(id) }
        @traces.each do |id, indexes|
          next unless discovered.key?(id)
          raise Invalid, "invalid references" unless indexes.is_a?(Array) && indexes.size <= @dictionary.size
          inputs = indexes.map do |index|
            raise Invalid, "invalid reference" unless index.is_a?(Integer) && index.between?(0, @dictionary.size - 1)
            @dictionary.fetch(index)
          end
          context = inputs.find { |input| input.key == "$context" && input.suite? }
          definition = snapshot.test_definition_input(id)
          unless context && context.fingerprint.digest == snapshot.signature &&
              definition && inputs.any? { |input| input.id == definition.id }
            yield id, nil
            next
          end
          yield id, TestSnapshot.new(test_id: id, inputs: inputs, recorded_at: "", run_id: @origin)
        end
      end

      private

      def decode(row)
        raise Invalid, "invalid input" unless row.is_a?(Array) && row.size == 8
        provider, key, facet, root, path, digest, scope, state = row
        valid_fields = [provider, key, facet, digest].all?(String) &&
          [root, path].all? { |field| field.nil? || field.is_a?(String) } &&
          %w[test suite].include?(scope) && %w[known missing].include?(state)
        raise Invalid, "invalid input fields" unless valid_fields
        Input.new(provider: provider, key: key, facet: facet, root: root, relative_path: path,
          fingerprint: Fingerprint.new(state: state.to_sym, digest: digest, reason: nil), scope: scope)
      end
    end

    class LayerCache
      def initialize(directory, snapshot)
        @directory = File.expand_path(directory)
        @snapshot = snapshot
        @output = File.join(@directory, "out", "#{SecureRandom.uuid}.json.gz")
      end

      # The transport orders generations newest first. Files in one generation
      # have no ordering. Conflicting writers and retries mask older passes.
      def restore(ids)
        wanted = ids.to_h { |id| [id, true] }
        resolved = {}
        Dir.glob(File.join(@directory, "in", "*", "*.gz")).group_by { |file| File.dirname(file) }.sort.each do |_, files|
          break if wanted.empty?
          group = {}
          files.each do |file|
            Layer.new(file, @snapshot.signature).each(wanted, @snapshot) do |id, candidate|
              group[id] = if !group.key?(id) || group[id]&.inputs == candidate&.inputs
                candidate
              end
            end
          end
          group.each_key { |id| wanted.delete(id) }
          resolved.merge!(group)
        end
        resolved.compact
      rescue ArgumentError, JSON::ParserError, Zlib::Error, SystemCallError, EOFError => error
        warn "Testmon: ignoring incomplete layer history (#{error.class})"
        {}
      end

      # Leave a retry record until the runtime has committed validated results.
      def begin_execution(selection)
        write({}, selection.selected) unless selection.selected.empty?
        summary = {discovered: selection.discovered, selected: selection.selected}
        File.write(File.join(@directory, "selection.json"), JSON.generate(summary))
      end

      def finish(store, selection, previous)
        compact = File.file?(File.join(@directory, "compact"))
        return if selection.selected.empty? && !compact
        fresh = store.snapshots_for(selection.selected)
        retries = store.retries_for(selection.discovered).keys
        records = compact ? previous.merge(fresh) : fresh
        write(records.except(*retries), retries)
      end

      private

      def write(records, retries)
        FileUtils.mkdir_p(File.dirname(@output))
        bytes = Layer.encode(@snapshot.signature, records, retries)
        raise Layer::Invalid, "layer too large" if bytes.bytesize > Layer::MAX_BYTES
        temporary = "#{@output}.partial"
        Zlib::GzipWriter.open(temporary, Zlib::BEST_SPEED) { |stream| stream.write(bytes) }
        File.rename(temporary, @output)
        warn "Testmon layer: #{records.size} passed, #{retries.size} pending (#{File.size(@output)} bytes)."
      end
    end
  end
end
