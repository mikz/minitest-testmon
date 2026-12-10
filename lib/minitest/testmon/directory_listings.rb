# frozen_string_literal: true

module Minitest
  module Testmon
    # A test that lists a directory can see a file that did not exist when it
    # last ran. Native TracePoint events do not expose Dir's arguments, so
    # capture the listed directory at the Ruby boundary, as DirectFileReads
    # does for reads, and leave Dir's own behaviour and return values intact.
    module DirectoryListings
      GUARD = :minitest_testmon_directory_listing
      GLOB_METACHARACTERS = /[*?\[{\\]/
      @observers = [].freeze

      LISTING_METHODS = %i[glob [] children each_child entries foreach empty?].freeze
      NATIVE = LISTING_METHODS.to_h { |name| [name, Dir.singleton_class.instance_method(name)] }.freeze
      REENTRY = :minitest_testmon_directory_listing_reentry

      # A suite may save Dir.glob as a Method, which is this wrapper, and call
      # it from its own replacement. A nested call therefore goes straight to
      # the native method rather than back through that replacement.
      module Methods
        LISTING_METHODS.each do |name|
          define_method(name) do |*args, **options, &block|
            depth = Thread.current[REENTRY] ||= {}
            return NATIVE.fetch(name).bind_call(self, *args, **options, &block) if depth[name]

            begin
              depth[name] = true
              DirectoryListings.observe(name, args, options, caller_locations(1, 1).first) if DirectoryListings.active?
              super(*args, **options, &block)
            ensure
              depth.delete(name)
            end
          end
        end
      end

      class << self
        def subscribe(observer)
          Dir.singleton_class.prepend(Methods) unless Dir.singleton_class < Methods
          @observers = (@observers + [observer]).freeze
        end

        def unsubscribe(observer)
          @observers = @observers.reject { |item| ObjectIdentity.equal?(item, observer) }.freeze
        end

        def active?
          return false unless Ractor.current == Ractor.main
          !@observers.empty? && !Thread.current.thread_variable_get(GUARD)
        end

        # Only project code counts. A library that lists a directory once per
        # process, such as an autoloader, would attribute the listing to
        # whichever test happened to run first in each worker.
        def observe(name, args, options, location)
          return unless location
          observers = @observers.select { |observer| observer.direct_read_callsite?(location) }
          return if observers.empty?

          case name
          when :glob then globbed(args.first, options[:base], observers)
          when :[] then globbed(args, options[:base], observers)
          else listed(args.first, recursive: false, observers: observers)
          end
        end

        def globbed(patterns, base, observers = @observers)
          Array(patterns).flatten.each do |pattern|
            next unless pattern.respond_to?(:to_path) || pattern.respond_to?(:to_str)
            directory, recursive = glob_directory(File.path(pattern), base)
            listed(directory, recursive: recursive, observers: observers)
          end
        rescue TypeError, ArgumentError, Encoding::CompatibilityError
          nil
        end

        # The directory is the literal part of the pattern before its first
        # metacharacter. A wildcard that spans a separator lists subdirectories.
        def glob_directory(pattern, base)
          pattern = File.join(File.path(base), pattern) if base && !pattern.start_with?(File::SEPARATOR)
          literal, wildcard, rest = pattern.partition(GLOB_METACHARACTERS)
          return [File.dirname(pattern), false] if wildcard.empty?

          boundary = literal.rindex(File::SEPARATOR)
          directory = boundary ? literal[0..boundary] : "."
          directory = File::SEPARATOR if directory.empty?
          remainder = literal[(boundary ? boundary + 1 : 0)..] + wildcard + rest
          [directory, remainder.include?(File::SEPARATOR)]
        end

        def listed(path, recursive:, observers: @observers)
          return unless path.respond_to?(:to_path) || path.respond_to?(:to_str)

          previous_guard = Thread.current.thread_variable_get(GUARD)
          begin
            Thread.current.thread_variable_set(GUARD, true)
            directory = File.expand_path(File.path(path))
            observers.each { |observer| observer.record_directory_listing(directory, recursive) }
          ensure
            Thread.current.thread_variable_set(GUARD, previous_guard)
          end
        rescue TypeError, ArgumentError, Encoding::CompatibilityError
          nil
        end
      end
    end
  end
end
