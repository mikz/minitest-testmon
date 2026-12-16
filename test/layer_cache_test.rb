# frozen_string_literal: true

require_relative "test_helper"
require "open3"
require "rbconfig"
require "json"

class LayerCacheTest < TestmonTestCase
  EXECUTABLE = File.expand_path("../exe/minitest-testmon", __dir__)

  def test_separate_producers_repartition_and_compact_without_losing_affected_tests
    with_project do |project|
      prepare(project)
      a = execute(project, "a", files: ["left"])
      b = execute(project, "b", files: ["right"])
      assert_equal ["LeftTest#test_value"], a
      assert_equal ["RightTest#test_value"], b
      assert_empty execute(project, "combined", layers: [%w[a b]], compact: true)
      assert_empty execute(project, "view", files: ["left"], layers: [%w[combined]])
      change(project, "left", 2)
      assert_equal a, execute(project, "delta", layers: [%w[combined]], expected: "2")
      assert_empty execute(project, "warm", layers: [%w[delta], %w[combined]], expected: "2")
      change(project, "right", 3)
      assert_equal b, execute(project, "changed", layers: [%w[delta], %w[combined]], expected: "2", success: false)
    end
  end

  def test_repartition_checks_each_trace_and_requires_current_shared_inputs
    with_project do |project|
      prepare(project)
      write_file(File.join(project, "lib/accessor.rb"), "class Accessor; attr_reader :value; end")
      left = execute(project, "a", files: ["left"], extra: "accessor")
      right = execute(project, "b", files: ["right"])
      assert_empty execute(project, "combined", layers: [%w[a b]])
      assert_equal right, execute(project, "promoted", layers: [%w[a b]], extra: "accessor")
      write_file(File.join(project, "lib/accessor.rb"), "class Accessor; attr_reader :another; end")
      assert_equal left, execute(project, "changed", layers: [%w[a b]])
    end
  end

  def test_an_intermittent_request_stays_a_dependency_after_a_quiet_run
    with_project do |project|
      prepare(project)
      change(project, "preview", 1)
      file = File.join(project, "test/left_test.rb")
      write_file(file, <<~RUBY)
        require "minitest/autorun"
        require_relative "../lib/left"
        require_relative "../lib/preview"
        class LeftTest < Minitest::Test
          def test_value
            assert_equal Integer(ENV.fetch("EXPECTED")), Left.value
            assert_equal 1, Preview.value if ENV["OUTCOME"] == "prefetch"
          end
        end
      RUBY

      execute(project, "first", outcome: "prefetch")
      change(project, "left", 2)
      left = ["LeftTest#test_value"]
      assert_equal left, execute(project, "quiet", layers: [%w[first]], expected: "2", compact: true)
      assert_empty execute(project, "unchanged", layers: [%w[quiet]], expected: "2")
      change(project, "preview", 2)
      assert_equal left, execute(project, "affected", layers: [%w[quiet]], expected: "2", outcome: "prefetch", success: false)
    end
  end

  def test_failed_or_skipped_execution_masks_an_older_success
    with_project do |project|
      prepare(project)
      execute(project, "base")
      %w[fail skip].each do |outcome|
        execute(project, outcome, files: ["left"], outcome: outcome, success: outcome == "skip")
        assert_equal ["LeftTest#test_value"], execute(project, "after-#{outcome}", layers: [[outcome], %w[base]])
      end
    end
  end

  def test_conflicting_writers_only_invalidate_the_overlapping_test
    with_project do |project|
      prepare(project)
      execute(project, "base")
      change(project, "left", 2)
      execute(project, "other", files: ["left"], expected: "2")
      %w[base other].permutation.each_with_index do |order, index|
        assert_equal ["LeftTest#test_value"], execute(project, "conflict-#{index}", layers: [order], expected: "2")
      end
    end
  end

  def test_bad_history_configuration_and_new_tests_fail_open
    with_project do |project|
      prepare(project)
      prepare_file(project, "extra")
      baseline = execute(project, "base")
      execute(project, "second")
      File.binwrite(output(project, "second"), "truncated")
      assert_equal baseline, execute(project, "cold", layers: [%w[second], %w[base]])
      assert_equal ["ExtraTest#test_value"], execute(project, "added", files: %w[left right extra], layers: [%w[base]])
      write_file(File.join(project, ".minitest-testmon.rb"), "Minitest::Testmon.configure { |c| c.portable_cache true }")
      assert_equal baseline, execute(project, "incompatible", layers: [%w[base]])
    end
  end

  private

  def prepare(project)
    %w[left right].each { |name| prepare_file(project, name) }
  end

  def change(project, name, value)
    write_file(File.join(project, "lib", "#{name}.rb"), "module #{name.capitalize}; def self.value = #{value}; end")
  end

  def prepare_file(project, name)
    change(project, name, 1)
    write_file(File.join(project, "test", "#{name}_test.rb"), <<~RUBY)
      require "minitest/autorun"
      require_relative "../lib/#{name}"

      class #{name.capitalize}Test < Minitest::Test
        def test_value
          flunk if ENV["OUTCOME"] == "fail"
          skip if ENV["OUTCOME"] == "skip"
          expected = ("#{name}" == "left") ? Integer(ENV.fetch("EXPECTED")) : 1
          assert_equal expected, #{name.capitalize}.value
        end
      end
    RUBY
  end

  def output(project, name)
    Dir[File.join(project, "tmp", name, "out", "*.gz")].fetch(0)
  end

  def execute(project, name, files: %w[left right], layers: [], compact: false, extra: nil, outcome: "", expected: "1", success: true)
    directory = File.join(project, "tmp", name)
    FileUtils.mkdir_p(directory)
    layers.each_with_index do |group, rank|
      path = File.join(directory, "in", rank.to_s)
      FileUtils.mkdir_p(path)
      group.each { |producer| FileUtils.cp(output(project, producer), path) }
    end
    FileUtils.touch(File.join(directory, "compact")) if compact
    db = File.join(directory, "cache.sqlite3")
    env = {"MINITEST_TESTMON_LAYERS" => directory, "EXPECTED" => expected, "OUTCOME" => outcome}
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, EXECUTABLE, "run", "--database", db, "--",
      RbConfig.ruby, "-Itest", "-Ilib", *(extra ? ["-r", extra] : []), "-e", files.map { |file| "require '#{file}_test'" }.join(";"), chdir: project)
    assert_equal success, status.success?, "#{name}: #{stdout.byteslice(0, 900)} #{stderr}"
    store = Minitest::Testmon::Store.new(db)
    report = store.report
    assert report, stderr
    assert_equal true, report.fetch("ready"), stderr if success
    report.fetch("tests").fetch("executed")
  ensure
    store&.close
  end
end
