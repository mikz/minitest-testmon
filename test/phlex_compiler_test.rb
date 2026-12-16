# frozen_string_literal: true

require_relative "test_helper"
require "open3"

class PhlexCompilerTest < TestmonTestCase
  if Gem.loaded_specs.fetch("phlex").version.segments.first == 3
    def test_precompiled_component
      verify_selection("Phlex::Compiler.precompile(Card)")
    end
  end

  def test_render_without_precompilation
    verify_selection("")
  end

  private

  def verify_selection(setup)
    with_project do |project|
      template = write_file(File.join(project, "card.rb"), <<~RUBY)
        class Card < Phlex::HTML
          def view_template
            h1 { "Hello" }
          end
        end
      RUBY
      write_file(File.join(project, "suite.rb"), <<~RUBY)
        require "minitest/autorun"
        require "minitest/testmon_plugin"
        require "phlex"
        require_relative "card"
        #{setup}
        class RenderTest < Minitest::Test
          def test_first = check_card
          def test_second = check_card
          def test_control = assert_equal(4, 2 + 2)

          def check_card
            html = Card.new.call
            source = Card.instance_method(:view_template).source_location.first
            if Gem.loaded_specs.fetch("phlex").version.segments.first == 2
              assert_equal File.expand_path("card.rb"), source
            else
              assert_equal File.expand_path("card.rb"), Phlex.__compiled_source_maps__.fetch(source).path
            end
            assert_equal "<h1>Hello</h1>", html
          end
        end
      RUBY
      check_run(project, 3)
      check_run(project, 0)
      original = File.read(template)
      write_file(template, original.sub("Hello", "Broken"))
      check_run(project, 2, failures: 2)
      write_file(template, original)
      check_run(project, 2)
      check_run(project, 0)
    end
  end

  def check_run(project, count, failures: 0)
    output, status = Open3.capture2e({"MINITEST_TESTMON" => "1"}, RbConfig.ruby,
      "-I#{File.expand_path("../lib", __dir__)}", "suite.rb", chdir: project)
    assert_equal failures.zero?, status.success?, output
    assert_match(/#{count} runs, \d+ assertions, #{failures} failures, 0 errors/, output)
  end
end
