# frozen_string_literal: true

require 'rbconfig'
require_relative 'decoder_library'

module Irasutoya
  module WindowsDecoderLibrary
    extend FFI::Library

    SEARCH_FLAGS = 0x00000900 # LOAD_LIBRARY_SEARCH_DLL_LOAD_DIR | LOAD_LIBRARY_SEARCH_SYSTEM32

    ffi_lib 'kernel32'
    ffi_convention :stdcall
    attach_function :load_library, :LoadLibraryExW, %i[buffer_in pointer uint32], :pointer, blocking: false
    attach_function :get_proc_address, :GetProcAddress, %i[pointer string], :pointer, blocking: false
    attach_function :free_library, :FreeLibrary, [:pointer], :int, blocking: false

    def self.bind(target, names, exports)
      directory = decoder_directory
      functions = names.lazy.filter_map { |name| load_functions(File.join(directory, name), exports) }.first
      raise LoadError, "Could not load a Windows image decoder from #{directory}" unless functions

      functions.each do |method, function|
        target.define_singleton_method(method) { |*args| function.call(*args) }
      end
    end

    def self.decoder_directory
      RbConfig::CONFIG.fetch('bindir')
    end

    def self.load_functions(path, exports)
      wide_path = "#{path.tr('/', '\\')}\0".encode(Encoding::UTF_16LE).b
      handle = load_library(wide_path, nil, SEARCH_FLAGS)
      return if handle.null?

      # Keep the load reference when all exports are available.
      functions = exports.transform_values do |symbol, arguments, result|
        address = get_proc_address(handle, symbol.to_s)
        return nil if address.null?

        FFI::Function.new(result, arguments, address, blocking: DecoderLibrary::BLOCKING)
      end
    ensure
      free_library(handle) if handle && !handle.null? && !functions
    end

    private_class_method :decoder_directory, :load_functions, :load_library, :get_proc_address, :free_library
  end
  private_constant :WindowsDecoderLibrary
end
