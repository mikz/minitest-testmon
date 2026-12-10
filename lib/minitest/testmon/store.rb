# frozen_string_literal: true

require "fileutils"
require "json"
require "securerandom"
require "socket"
require "sqlite3"
require "time"
require_relative "persisted_input_set"

module Minitest
  module Testmon
    RetryState = Data.define(:test_id, :outcome, :updated_at)

    # SQLite persistence for per-test dependency snapshots. Selector owns the
    # read-side decision; this class atomically validates and publishes run
    # evidence while owning durable state, leases, and receipts.
    class Store
      SCHEMA_VERSION = 10
      DEFAULT_RETAINED_REPORTS = 10
      INPUT_COLUMNS = %w[provider input_key facet root relative_path digest scope state].freeze
      SchemaIncompatible = Class.new(StandardError)

      attr_reader :path, :recovered_run_id

      def initialize(path, retained_reports: DEFAULT_RETAINED_REPORTS)
        @path = File.expand_path(path)
        @retained_reports = Integer(retained_reports)
        raise ArgumentError, "retained reports must be a positive integer" unless @retained_reports.positive?

        @leased = false
        @lease_token = nil
        @lease_owner_pid = nil
        @lease_run_id = nil
        FileUtils.mkdir_p(File.dirname(@path))
        connect
        validate_or_rebuild!
      end

      # standard:disable Lint/RescueException
      def close
        release_error = nil
        begin
          release_lease! if @leased && @lease_owner_pid == Process.pid && connected?
        rescue Exception => error
          release_error = error
        ensure
          @database&.close
          @database = nil
        end
        raise release_error if release_error
      end
      # standard:enable Lint/RescueException

      def connected?
        !@database.nil? && !@database.closed?
      end

      def revision
        value = metadata("revision")
        value && Integer(value)
      end
      alias_method :generation, :revision

      def snapshots_for(test_ids)
        ids = normalize_ids(test_ids)
        return {} if ids.empty?

        snapshots = rows_for_ids("test_snapshots", ids).to_h do |row|
          test_id = row.fetch("test_id")
          [test_id, TestSnapshot.new(
            test_id: test_id,
            inputs: [],
            recorded_at: row.fetch("recorded_at"),
            run_id: row.fetch("run_id")
          )]
        end
        inputs_for(ids).group_by { |test_id, _input| test_id }.each do |test_id, pairs|
          existing = snapshots.fetch(test_id)
          snapshots[test_id] = TestSnapshot.new(
            test_id: test_id,
            inputs: pairs.map(&:last),
            recorded_at: existing.recorded_at,
            run_id: existing.run_id
          )
        end
        snapshots.sort.to_h.freeze
      end

      def retries_for(test_ids)
        ids = normalize_ids(test_ids)
        return {} if ids.empty?

        rows_for_ids("retry_tests", ids).to_h do |row|
          state = RetryState.new(
            test_id: row.fetch("test_id"),
            outcome: row.fetch("outcome").to_sym,
            updated_at: row.fetch("updated_at")
          )
          [state.test_id, state]
        end.freeze
      end

      def begin_run(run_id:, mode: :run, context_signature: nil)
        @database.execute(
          <<~SQL,
            INSERT OR IGNORE INTO run_receipts(
              id, mode, state, context_signature, base_revision, started_at
            ) VALUES (?, ?, 'pending', ?, ?, ?)
          SQL
          [run_id.to_s, mode.to_s, context_signature, revision, timestamp]
        )
        prune_run_receipts
        run_id.to_s
      end

      def acquire_lease!(run_id: nil)
        raise PhaseError, "cache lease is already held" if @leased
        transaction do
          existing = @database.get_first_row("SELECT token, owner_pid, owner_host, run_id FROM leases WHERE name = 'cache'")
          if existing && lease_owner_alive?(existing)
            raise LeaseUnavailable, "cache_lease_unavailable"
          end
          if existing
            @recovered_run_id = existing["run_id"]
            abandon_run(@recovered_run_id, "worker_incomplete")
            @database.execute("DELETE FROM leases WHERE name = 'cache'")
          end

          @lease_token = SecureRandom.uuid
          @lease_owner_pid = Process.pid
          @lease_run_id = run_id&.to_s
          @database.execute(
            "INSERT INTO leases(name, token, owner_pid, owner_host, run_id, created_at) VALUES ('cache', ?, ?, ?, ?, ?)",
            [@lease_token, @lease_owner_pid, Socket.gethostname, @lease_run_id, timestamp]
          )
        end
        @leased = true
        true
      rescue SQLite3::BusyException, SQLite3::LockedException
        clear_lease
        raise LeaseUnavailable, "cache_lease_unavailable"
      rescue
        clear_lease unless @lease_token
        raise
      end

      # Persist the exact execution intent before Minitest can run. The retry
      # rows are intentionally committed separately from publication so a
      # killed process re-runs only the entities that may have partial evidence.
      def start_execution(run_id:, selection:)
        require_owned_lease!
        transaction do
          verify_lease!
          verify_revision!(selection.base_revision)
          now = timestamp
          selection.selected.each { |test_id| upsert_retry(test_id, :running, now) }
          @database.execute(
            <<~SQL,
              INSERT INTO run_receipts(
                id, mode, state, base_revision, selected_json, started_at
              ) VALUES (?, 'run', 'running', ?, ?, ?)
              ON CONFLICT(id) DO UPDATE SET
                state='running',
                base_revision=excluded.base_revision,
                selected_json=excluded.selected_json
            SQL
            [run_id.to_s, selection.base_revision, CanonicalJSON.generate(selection.selected), now]
          )
        end
        true
      end

      def checkpoint(run_id:, base_revision:, snapshots:)
        require_owned_lease!
        transaction do
          verify_lease!
          verify_revision!(base_revision)
          row = @database.get_first_row("SELECT selected_json, state FROM run_receipts WHERE id = ?", [run_id])
          raise PhaseError, "checkpoint requires the active run" unless row && row["state"] == "running" && @lease_run_id == run_id
          selected = CanonicalJSON.parse(row.fetch("selected_json"))
          ids = snapshots.map(&:test_id)
          raise PhaseError, "duplicate checkpoint test" unless ids.uniq == ids
          progress = checkpoint_progress(run_id)
          snapshots.each do |snapshot|
            unless selected.include?(snapshot.test_id) && snapshot.run_id == run_id &&
                !progress.fetch("accepted_ids").include?(snapshot.test_id)
              raise PhaseError, "invalid checkpoint test"
            end
            replace_snapshot(snapshot)
            @database.execute("DELETE FROM retry_tests WHERE test_id = ?", [snapshot.test_id])
          end
          unless snapshots.empty?
            set_metadata("revision", ((revision || 0) + 1).to_s)
            progress["accepted_ids"] = (progress.fetch("accepted_ids") + snapshots.map(&:test_id)).sort
            progress["count"] += 1
            write_progress(run_id, progress)
          end
          revision
        end
      end

      def checkpoint_progress(run_id)
        value = @database.get_first_value("SELECT checkpoint_json FROM run_receipts WHERE id = ?", [run_id])
        value ? CanonicalJSON.parse(value) : {"count" => 0, "accepted_ids" => [], "stop_reason" => nil}
      end

      def stop_learning(run_id, reason)
        require_owned_lease!
        transaction do
          verify_lease!
          progress = checkpoint_progress(run_id)
          progress["stop_reason"] ||= reason.to_s
          write_progress(run_id, progress)
        end
      end

      def invalidate_checkpoint(run_id, test_id)
        require_owned_lease!
        transaction do
          verify_lease!
          progress = checkpoint_progress(run_id)
          if progress.fetch("accepted_ids").delete(test_id)
            @database.execute("DELETE FROM test_snapshots WHERE test_id = ? AND run_id = ?", [test_id, run_id])
            set_metadata("revision", ((revision || 0) + 1).to_s)
            write_progress(run_id, progress)
          end
          upsert_retry(test_id, :running)
          revision
        end
      end

      def publish(evidence)
        require_owned_lease!
        transaction do
          verify_lease!
          verify_revision!(evidence.base_revision)
          accepted_ids = checkpoint_progress(evidence.run_id).fetch("accepted_ids")
          if !(evidence.complete && evidence.source_stable && evidence.valid_ledger?)
            reason = if evidence.publication_reason
              evidence.publication_reason
            elsif !evidence.source_stable
              "source_drift"
            elsif !evidence.complete
              "provider_incomplete"
            else
              "provider_incomplete"
            end
            reject_evidence(evidence, reason)
          elsif evidence.failed?
            reject_evidence(evidence, "test_failure")
          elsif !evidence.publishable_snapshots?(accepted_ids: accepted_ids)
            reject_evidence(evidence, "provider_incomplete")
          else
            remaining = evidence.passed_ids - accepted_ids
            reconciled = reconcile_checkpoint_suite_inputs!(run_id: evidence.run_id,
              accepted_ids: accepted_ids, passed_ids: evidence.passed_ids, final_suite_inputs: evidence.final_suite_inputs)
            next_revision = (remaining.empty? && !reconciled) ? revision : (revision || 0) + 1
            remaining.each do |test_id|
              replace_snapshot(evidence.snapshots.fetch(test_id))
              @database.execute("DELETE FROM retry_tests WHERE test_id = ?", [test_id])
            end
            evidence.outcomes.each do |test_id, outcome|
              upsert_retry(test_id, outcome) if outcome == :skipped
            end
            set_metadata("revision", next_revision.to_s) if next_revision

            published = publish_report(evidence.report, next_revision, evidence.publication_reason)
            finalize_run(evidence.run_id, published, state: "complete")
            published
          end
        end
      end

      def release_lease!
        return false unless @leased && @lease_owner_pid == Process.pid
        raise PhaseError, "cache store is disconnected" unless connected?
        transaction do
          verify_lease!
          abandon_run(@lease_run_id, "worker_incomplete")
          @database.execute("DELETE FROM leases WHERE name = 'cache' AND token = ?", [@lease_token])
        end
        clear_lease
        true
      rescue SQLite3::BusyException, SQLite3::LockedException
        raise LeaseUnavailable, "cache_lease_unavailable"
      end

      def disconnect_for_fork!
        require_owned_lease!
        @database.close
        @database = nil
        true
      end

      def reconnect!
        return true if connected?
        raise PhaseError, "only the lease-owning parent may reconnect" unless @leased && @lease_owner_pid == Process.pid
        connect
        validate_or_rebuild!
        verify_lease!
        true
      end

      def report(run_id = nil)
        row = if run_id
          @database.get_first_row("SELECT report_json FROM run_receipts WHERE id = ? AND state = 'complete'", [run_id.to_s])
        else
          @database.get_first_row("SELECT report_json FROM run_receipts WHERE state = 'complete' ORDER BY finished_at DESC, rowid DESC LIMIT 1")
        end
        row && CanonicalJSON.parse(row.fetch("report_json"))
      rescue JSON::ParserError
        nil
      end

      def runs(limit: 20)
        @database.execute(
          <<~SQL,
            SELECT id, mode, state, base_revision, published_revision,
                   publication_reason, checkpoint_json, started_at, finished_at
            FROM run_receipts ORDER BY started_at DESC LIMIT ?
          SQL
          [Integer(limit)]
        ).map do |row|
          value = row.delete("checkpoint_json")
          row.merge("checkpoints" => value ? CanonicalJSON.parse(value) : {"count" => 0, "accepted_ids" => [], "stop_reason" => nil})
        end
      end

      def explain(terms = [], generation: revision)
        return [] unless generation == revision
        requested = Array(terms).map(&:to_s)
        @database.execute(<<~SQL).filter_map do |row|
          SELECT test_inputs.root, test_inputs.relative_path, test_inputs.facet,
                 test_inputs.digest AS fingerprint, test_inputs.test_id,
                 test_inputs.provider, test_inputs.input_key
          FROM expanded_test_inputs AS test_inputs
          ORDER BY test_inputs.root, test_inputs.relative_path,
                   test_inputs.facet, test_inputs.test_id
        SQL
          path = if row["root"] && row["relative_path"]
            "#{row.fetch("root")}:#{row.fetch("relative_path")}"
          else
            row.fetch("input_key")
          end
          next unless requested.empty? || requested.any? { |term| path.include?(term) || row.fetch("test_id").include?(term) }
          {
            path: path,
            facet: row.fetch("facet"),
            fingerprint: row.fetch("fingerprint"),
            test_id: row.fetch("test_id"),
            provider: row.fetch("provider")
          }
        end
      end

      def published_inventory
        row = @database.get_first_row(<<~SQL)
          SELECT report_json FROM run_receipts
          WHERE state = 'complete' AND published_revision IS NOT NULL
          ORDER BY finished_at DESC, rowid DESC LIMIT 1
        SQL
        return unless row
        CanonicalJSON.parse(row.fetch("report_json"))["inventory"]
      rescue JSON::ParserError
        nil
      end

      private

      def connect
        @database = SQLite3::Database.new(path)
        @database.results_as_hash = true
        # Brief physical reader locks must not reject an otherwise valid write.
        # Logical lease ownership is checked separately and never retried.
        @database.busy_timeout = 250
        @database.execute("PRAGMA foreign_keys = ON")
      end

      def validate_or_rebuild!
        if schema_present?
          integrity = @database.get_first_value("PRAGMA integrity_check")
          raise SQLite3::CorruptException, integrity unless integrity == "ok"
          migrate_checkpoint_schema! if %w[6 7].include?(metadata("schema_version"))
          migrate_suite_input_schema! if metadata("schema_version") == "8"
          migrate_lease_host_schema! if metadata("schema_version") == "9"
          raise SchemaIncompatible, "schema mismatch" unless metadata("schema_version") == SCHEMA_VERSION.to_s
        else
          # Another opener may finish initialization before this one gets the
          # creation lock. Revalidate its committed schema after releasing it.
          validate_or_rebuild! unless create_schema!
        end
      rescue SQLite3::BusyException, SQLite3::LockedException
        raise LeaseUnavailable, "cache_lease_unavailable"
      rescue SchemaIncompatible
        quarantine_and_rebuild!("incompatible")
      rescue SQLite3::CorruptException, SQLite3::NotADatabaseException
        quarantine_and_rebuild!("corrupt")
      rescue SQLite3::Exception, SystemCallError, IOError => error
        raise Error, "cache_unavailable: #{error.message}"
      end

      def schema_present?
        @database.get_first_value("SELECT 1 FROM sqlite_master WHERE type='table' AND name='metadata'") == 1
      end

      def database_empty?
        @database.get_first_value("SELECT 1 FROM sqlite_master WHERE type='table' AND name NOT LIKE 'sqlite_%' LIMIT 1").nil?
      end

      def create_schema!
        transaction do
          next false if schema_present?
          raise SchemaIncompatible, "metadata table is missing" unless database_empty?
          write_schema!
          true
        end
      end

      def write_schema!
        @database.execute_batch(<<~SQL)
          PRAGMA foreign_keys = ON;
          CREATE TABLE metadata (key TEXT PRIMARY KEY, value TEXT NOT NULL);
          CREATE TABLE leases (
            name TEXT PRIMARY KEY CHECK (name = 'cache'),
            token TEXT NOT NULL UNIQUE,
            owner_pid INTEGER NOT NULL,
            owner_host TEXT,
            run_id TEXT,
            created_at TEXT NOT NULL
          );
          CREATE TABLE test_snapshots (
            test_id TEXT PRIMARY KEY,
            recorded_at TEXT NOT NULL,
            run_id TEXT NOT NULL
          );
          CREATE TABLE test_inputs (
            test_id TEXT NOT NULL REFERENCES test_snapshots(test_id) ON DELETE CASCADE,
            provider TEXT NOT NULL,
            input_key TEXT NOT NULL,
            facet TEXT NOT NULL,
            root TEXT,
            relative_path TEXT,
            digest TEXT,
            scope TEXT NOT NULL CHECK (scope IN ('test', 'suite')),
            state TEXT NOT NULL CHECK (state IN ('known', 'missing')),
            PRIMARY KEY(test_id, provider, input_key)
          );
          CREATE INDEX test_inputs_identity ON test_inputs(provider, input_key);
          CREATE TABLE retry_tests (
            test_id TEXT PRIMARY KEY,
            outcome TEXT NOT NULL,
            updated_at TEXT NOT NULL
          );
          CREATE TABLE run_receipts (
            id TEXT PRIMARY KEY,
            mode TEXT NOT NULL,
            state TEXT NOT NULL CHECK (state IN ('pending', 'running', 'complete', 'abandoned')),
            context_signature TEXT,
            base_revision INTEGER,
            published_revision INTEGER,
            selected_json TEXT,
            publication_reason TEXT,
            report_schema_version INTEGER,
            report_json TEXT,
            checkpoint_json TEXT,
            started_at TEXT NOT NULL,
            finished_at TEXT
          );
          CREATE INDEX run_receipts_finished ON run_receipts(state, finished_at);
        SQL
        create_suite_input_schema!
        set_metadata("schema_version", SCHEMA_VERSION.to_s)
      end

      def migrate_checkpoint_schema!
        transaction do
          next unless %w[6 7].include?(metadata("schema_version"))
          owner = @database.get_first_value("SELECT owner_pid FROM leases WHERE name = 'cache'")
          raise LeaseUnavailable, "cache_lease_unavailable" if owner && process_alive?(Integer(owner))
          if metadata("schema_version") == "6"
            @database.execute("ALTER TABLE test_inputs ADD COLUMN scope TEXT NOT NULL DEFAULT 'suite'")
          end
          @database.execute("ALTER TABLE run_receipts ADD COLUMN checkpoint_json TEXT")
          set_metadata("schema_version", "8")
        end
      end

      def create_suite_input_schema!
        @database.execute_batch(<<~SQL)
          CREATE TABLE suite_input_sets (id TEXT PRIMARY KEY);
          CREATE TABLE suite_input_set_members (
            set_id TEXT NOT NULL REFERENCES suite_input_sets(id),
            provider TEXT NOT NULL,
            input_key TEXT NOT NULL,
            facet TEXT NOT NULL,
            root TEXT,
            relative_path TEXT,
            digest TEXT,
            scope TEXT NOT NULL CHECK (scope = 'suite'),
            state TEXT NOT NULL CHECK (state IN ('known', 'missing')),
            PRIMARY KEY(set_id, provider, input_key)
          );
          ALTER TABLE test_snapshots ADD COLUMN suite_input_set_id TEXT REFERENCES suite_input_sets(id);
          CREATE INDEX test_snapshots_suite_set ON test_snapshots(suite_input_set_id);
          CREATE VIEW expanded_test_inputs AS
            SELECT test_id, provider, input_key, facet, root, relative_path, digest, scope, state FROM test_inputs
            UNION ALL
            SELECT snapshots.test_id, members.provider, members.input_key, members.facet,
                   members.root, members.relative_path, members.digest, members.scope, members.state
            FROM test_snapshots AS snapshots JOIN suite_input_set_members AS members
              ON members.set_id = snapshots.suite_input_set_id;
        SQL
      end

      def migrate_suite_input_schema!
        transaction do
          next unless metadata("schema_version") == "8"
          owner = @database.get_first_value("SELECT owner_pid FROM leases WHERE name = 'cache'")
          raise LeaseUnavailable, "cache_lease_unavailable" if owner && process_alive?(Integer(owner))
          create_suite_input_schema!
          set_metadata("schema_version", "9")
        end
      end

      def migrate_lease_host_schema!
        transaction do
          next unless metadata("schema_version") == "9"
          owner = @database.get_first_value("SELECT owner_pid FROM leases WHERE name = 'cache'")
          raise LeaseUnavailable, "cache_lease_unavailable" if owner && process_alive?(Integer(owner))
          @database.execute("ALTER TABLE leases ADD COLUMN owner_host TEXT")
          set_metadata("schema_version", SCHEMA_VERSION.to_s)
        end
      end

      def write_progress(run_id, progress)
        @database.execute("UPDATE run_receipts SET checkpoint_json = ? WHERE id = ?",
          [CanonicalJSON.generate(progress), run_id])
      end

      def quarantine_and_rebuild!(kind)
        begin
          @database.close
        rescue
          nil
        end
        suffix = Time.now.utc.strftime("%Y%m%dT%H%M%S")
        File.rename(path, "#{path}.#{kind}-#{suffix}-#{Process.pid}")
        connect
        create_schema!
      rescue SystemCallError => error
        raise Error, "cache_#{kind}_quarantine_failed: #{error.message}"
      end

      def reconcile_checkpoint_suite_inputs!(run_id:, accepted_ids:, passed_ids:, final_suite_inputs:)
        final_by_id = {}
        final_suite_inputs.each do |input|
          unless input.is_a?(Input) && input.suite? && input.known?
            raise PhaseError, "invalid final suite input"
          end
          raise PhaseError, "duplicate final suite input: #{input.id}" if final_by_id.key?(input.id)
          final_by_id[input.id] = input
        end
        eligible = accepted_ids & passed_ids
        return false if eligible.empty?
        snapshots = rows_for_ids("test_snapshots", eligible)
        unless snapshots.map { |row| row.fetch("test_id") }.sort == eligible.sort &&
            snapshots.all? { |row| row.fetch("run_id") == run_id }
          raise PhaseError, "checkpoint snapshot ownership mismatch"
        end
        final_rows = PersistedInputSet.new(final_suite_inputs).rows.to_h { |row| [row.first(2), row] }
        changed = false
        snapshots.group_by { |row| row["suite_input_set_id"] }.each do |old_set, group|
          old_rows = old_set ? @database.execute("SELECT * FROM suite_input_set_members WHERE set_id = ?", [old_set]) : []
          old_by_id = old_rows.to_h { |row| [[row.fetch("provider"), row.fetch("input_key")], row] }
          additions = []
          final_rows.each do |id, fields|
            if (old = old_by_id[id])
              raise PhaseError, "conflicting final suite input: #{id.join(":")}" unless old.values_at(*INPUT_COLUMNS) == fields
            else
              additions << final_by_id.fetch(InputId.new(provider: id.first, key: id.last))
            end
          end
          new_set = if additions.empty?
            old_set
          else
            persist_suite_input_set(old_rows.map { |row| persisted_input(row) } + additions)
          end
          ids = group.map { |row| row.fetch("test_id") }
          changed = reconcile_promoted_inputs!(ids, new_set) || changed if new_set
          next if new_set == old_set
          placeholders = (["?"] * ids.length).join(",")
          @database.execute("UPDATE test_snapshots SET suite_input_set_id = ? WHERE run_id = ? AND test_id IN (#{placeholders})", [new_set, run_id, *ids])
          raise PhaseError, "checkpoint snapshot ownership changed" unless @database.changes == ids.length
          changed = true
        end
        changed
      end

      def reconcile_promoted_inputs!(ids, set_id)
        placeholders = (["?"] * ids.length).join(",")
        shared_columns = INPUT_COLUMNS.map { |column| "members.#{column} AS shared_#{column}" }.join(", ")
        collisions = @database.execute(<<~SQL, [set_id, *ids])
          SELECT inputs.*, #{shared_columns}
          FROM test_inputs AS inputs JOIN suite_input_set_members AS members
            ON members.set_id = ? AND members.provider = inputs.provider AND members.input_key = inputs.input_key
          WHERE inputs.test_id IN (#{placeholders})
        SQL
        collisions.each do |row|
          fields = INPUT_COLUMNS.map { |column| (column == "scope") ? "suite" : row[column] }
          unless fields == INPUT_COLUMNS.map { |column| row.fetch("shared_#{column}") }
            raise PhaseError, "conflicting promoted suite input: #{row.fetch("test_id")}:#{row.fetch("input_key")}"
          end
        end
        return false if collisions.empty?
        @database.execute(<<~SQL, [*ids, set_id])
          DELETE FROM test_inputs
          WHERE test_id IN (#{placeholders}) AND EXISTS (
            SELECT 1 FROM suite_input_set_members AS members WHERE members.set_id = ?
              AND members.provider = test_inputs.provider AND members.input_key = test_inputs.input_key
          )
        SQL
        raise PhaseError, "promoted suite input rows changed" unless @database.changes == collisions.length
        true
      end

      def replace_snapshot(snapshot)
        snapshot.inputs.each do |input|
          raise PhaseError, "unknown input cannot be published: #{input.id}" unless input.known?
        end
        suite_inputs, test_inputs = snapshot.inputs.partition(&:suite?)
        set_id = persist_suite_input_set(suite_inputs)
        @database.execute(
          <<~SQL,
            INSERT INTO test_snapshots(test_id, recorded_at, run_id, suite_input_set_id)
            VALUES (?, ?, ?, ?)
            ON CONFLICT(test_id) DO UPDATE SET
              recorded_at=excluded.recorded_at,
              run_id=excluded.run_id,
              suite_input_set_id=excluded.suite_input_set_id
          SQL
          [snapshot.test_id, snapshot.recorded_at, snapshot.run_id, set_id]
        )
        @database.execute("DELETE FROM test_inputs WHERE test_id = ?", [snapshot.test_id])
        test_inputs.each do |input|
          @snapshot_input_insert ||= @database.prepare(<<~SQL)
            INSERT INTO test_inputs(
              test_id, provider, input_key, facet, root, relative_path, digest, scope, state
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          @snapshot_input_insert.execute(
            [
              snapshot.test_id, input.provider, input.key, input.facet, input.root,
              input.relative_path, input.fingerprint.digest, input.scope.to_s,
              input.fingerprint.state.to_s
            ]
          )
        end
      end

      def persist_suite_input_set(inputs)
        return if inputs.empty?
        unless @last_suite_inputs == inputs
          # Input is immutable, but callers can supply a mutable digest String.
          # Retain its value rather than allowing a later mutation to hit the memo.
          @last_suite_inputs = inputs.map do |input|
            digest = input.fingerprint.digest
            (digest.nil? || digest.frozen?) ? input : input.with(fingerprint: input.fingerprint.with(digest: digest.dup.freeze))
          end.freeze
          @last_suite_input_set = PersistedInputSet.new(@last_suite_inputs)
        end
        set = @last_suite_input_set
        @persisted_suite_sets ||= {}
        return set.id if @persisted_suite_sets.key?(set.id)
        unless @database.get_first_value("SELECT 1 FROM suite_input_sets WHERE id = ?", [set.id])
          @database.execute("INSERT INTO suite_input_sets(id) VALUES (?)", [set.id])
          @suite_input_insert ||= @database.prepare(<<~SQL)
            INSERT INTO suite_input_set_members(
              set_id, provider, input_key, facet, root, relative_path, digest, scope, state
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)
          SQL
          set.rows.each { |row| @suite_input_insert.execute([set.id, *row]) }
        end
        @persisted_suite_sets[set.id] = true
        set.id
      end

      def inputs_for(ids)
        placeholders = (["?"] * ids.length).join(",")
        pairs = @database.execute(
          <<~SQL,
            SELECT test_id, provider, input_key, facet, root, relative_path, digest, scope, state
            FROM test_inputs WHERE test_id IN (#{placeholders})
            ORDER BY test_id, provider, input_key
          SQL
          ids
        ).map { |row| [row.fetch("test_id"), persisted_input(row)] }
        references = @database.execute(
          "SELECT test_id, suite_input_set_id FROM test_snapshots WHERE test_id IN (#{placeholders}) AND suite_input_set_id IS NOT NULL", ids
        )
        grouped = references.group_by { |row| row.fetch("suite_input_set_id") }
        grouped.each do |set_id, snapshots|
          inputs = @database.execute(
            "SELECT provider, input_key, facet, root, relative_path, digest, scope, state FROM suite_input_set_members WHERE set_id = ? ORDER BY provider, input_key", [set_id]
          ).map { |row| persisted_input(row) }
          snapshots.each do |snapshot|
            inputs.each { |input| pairs << [snapshot.fetch("test_id"), input] }
          end
        end
        pairs
      end

      def persisted_input(row)
        fingerprint = case row.fetch("state")
        when "known" then Fingerprint.known(row.fetch("digest"))
        when "missing" then Fingerprint.new(state: :missing, digest: row.fetch("digest"), reason: :nonexistent)
        else raise PhaseError, "invalid persisted fingerprint state"
        end
        Input.new(
          key: row.fetch("input_key"),
          provider: row.fetch("provider"),
          facet: row.fetch("facet"),
          root: row["root"],
          relative_path: row["relative_path"],
          fingerprint: fingerprint,
          scope: row.fetch("scope").to_sym
        )
      end

      def reject_evidence(evidence, reason)
        evidence.outcomes.each do |test_id, outcome|
          upsert_retry(test_id, outcome) if %i[failed skipped].include?(outcome)
        end
        rejected = evidence.report.with_generation(revision).unpublished(reason)
        finalize_run(evidence.run_id, rejected, state: "complete")
        rejected
      end

      def publish_report(report, next_revision, reason)
        report.published(next_revision, reason: reason)
      end

      def finalize_run(run_id, report, state:)
        return report unless run_id
        payload = report.to_h.merge(checkpoints: checkpoint_progress(run_id))
        unless report.publication[:published]
          inventory = published_inventory
          payload = payload.merge(inventory: inventory) if inventory
        end
        @database.execute(
          <<~SQL,
            INSERT INTO run_receipts(
              id, mode, state, context_signature, base_revision,
              published_revision, publication_reason, report_schema_version,
              report_json, started_at, finished_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
            ON CONFLICT(id) DO UPDATE SET
              mode=excluded.mode,
              state=excluded.state,
              context_signature=excluded.context_signature,
              published_revision=excluded.published_revision,
              publication_reason=excluded.publication_reason,
              report_schema_version=excluded.report_schema_version,
              report_json=excluded.report_json,
              finished_at=excluded.finished_at
          SQL
          [
            run_id.to_s, report.mode, state, report.context_signature, revision,
            report.generation, report.publication[:reason], payload.fetch(:schema_version),
            CanonicalJSON.generate(payload), timestamp, timestamp
          ]
        )
        prune_run_receipts
        report
      end

      def abandon_run(run_id, reason)
        return unless run_id
        @database.execute(
          "UPDATE run_receipts SET state='abandoned', publication_reason=?, finished_at=? WHERE id=? AND state != 'complete'",
          [reason.to_s, timestamp, run_id.to_s]
        )
      end

      def upsert_retry(test_id, outcome, at = timestamp)
        @database.execute(
          <<~SQL,
            INSERT INTO retry_tests(test_id, outcome, updated_at) VALUES (?, ?, ?)
            ON CONFLICT(test_id) DO UPDATE SET outcome=excluded.outcome, updated_at=excluded.updated_at
          SQL
          [test_id.to_s, outcome.to_s, at]
        )
      end

      def rows_for_ids(table, ids)
        placeholders = (["?"] * ids.length).join(",")
        @database.execute("SELECT * FROM #{table} WHERE test_id IN (#{placeholders}) ORDER BY test_id", ids)
      end

      def normalize_ids(values)
        Array(values).map(&:to_s).uniq.sort
      end

      def metadata(key)
        @database.get_first_value("SELECT value FROM metadata WHERE key = ?", [key])
      end

      def set_metadata(key, value)
        @database.execute(
          "INSERT INTO metadata(key, value) VALUES (?, ?) ON CONFLICT(key) DO UPDATE SET value=excluded.value",
          [key, value]
        )
      end

      def verify_revision!(expected)
        return if revision == expected
        raise PhaseError, "stale_snapshot_revision"
      end

      def verify_lease!
        row = @database.get_first_row("SELECT token, owner_pid FROM leases WHERE name = 'cache'")
        valid = row && row.fetch("token") == @lease_token && Integer(row.fetch("owner_pid")) == @lease_owner_pid
        raise LeaseUnavailable, "cache_lease_unavailable" unless valid
      end

      def require_owned_lease!
        raise PhaseError, "exclusive cache lease is required" unless @leased && @lease_owner_pid == Process.pid
        raise PhaseError, "cache store is disconnected" unless connected?
      end

      # A cache copied out of a killed run (a CI cache saved after a
      # cancelled job) keeps that run's lease. A fresh container reuses the
      # same low PIDs, so a lease from another host is never live here.
      def lease_owner_alive?(lease)
        host = lease["owner_host"]
        return false if host && host != Socket.gethostname

        process_alive?(Integer(lease.fetch("owner_pid")))
      end

      def process_alive?(pid)
        Process.kill(0, pid)
        true
      rescue Errno::ESRCH
        false
      rescue Errno::EPERM
        true
      end

      def transaction
        @database.execute("BEGIN IMMEDIATE")
        value = yield
        @database.execute("COMMIT")
        value
      rescue
        begin
          @database.execute("ROLLBACK")
        rescue
          nil
        end
        raise
      ensure
        @snapshot_input_insert&.close
        @snapshot_input_insert = nil
        @suite_input_insert&.close
        @suite_input_insert = nil
        @persisted_suite_sets = nil
      end

      def prune_run_receipts
        @database.execute(<<~SQL, [@retained_reports])
          DELETE FROM run_receipts WHERE id IN (
            SELECT id FROM run_receipts ORDER BY started_at DESC, rowid DESC LIMIT -1 OFFSET ?
          )
        SQL
      end

      def timestamp
        Time.now.utc.iso8601(6)
      end

      def clear_lease
        @leased = false
        @lease_token = nil
        @lease_owner_pid = nil
        @lease_run_id = nil
      end
    end
  end
end
