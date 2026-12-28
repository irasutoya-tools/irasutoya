# frozen_string_literal: true

require 'ffi'

module Irasutoya
  module PosixFilesystem
    extend FFI::Library

    LINUX = RUBY_PLATFORM.include?('linux')
    LINUX_O_PATH = 0o10000000
    LINUX_AT_EMPTY_PATH = 0x1000
    # Search-only directory open flags from each platform's fcntl.h.
    DIRECTORY_SEARCH_FLAGS = {
      /darwin/ => 0x40100000,
      /freebsd/ => 0x00040000,
      /netbsd/ => 0x04200000, # O_EXEC | O_DIRECTORY
      /solaris|illumos/ => 0x00200000
    }.freeze

    ffi_lib [FFI::Library::LIBC]
    attach_function :openat, :openat, %i[int string int varargs], :int, blocking: true
    attach_function :close_descriptor, :close, [:int], :int, blocking: true
    attach_function :renameat, :renameat, %i[int string int string], :int, blocking: true
    attach_function :unlinkat, :unlinkat, %i[int string int], :int, blocking: true
    attach_function :fchmodat, :fchmodat, %i[int string uint int], :int, blocking: true if LINUX

    def self.open_existing_at(directory, entry, flags)
      descriptor = open_descriptor(directory, entry, flags, 0, 'open image destination entry')
      wrap_descriptor(descriptor, flags & File::WRONLY)
    end

    def self.with_temporary_file(directory, entry, access, mode, error)
      # @type var descriptor: Integer?
      # @type var file: File?
      descriptor = file = nil
      opened = Thread.handle_interrupt(Object => :never) do
        flags = access | File::CREAT | File::EXCL
        raw = descriptor = open_descriptor(directory, entry, flags, mode, error)
        file = wrap_descriptor(raw, access == File::RDWR ? 'r+b' : access)
      end
      yield opened
    ensure
      file&.close
      unlinkat(directory, entry, 0) if descriptor
    end

    def self.open_descriptor(directory, entry, flags, mode, error)
      descriptor = openat(directory, entry, flags, :int, mode)
      raise SystemCallError.new(error, FFI.errno) if descriptor.negative?

      descriptor
    end

    def self.wrap_descriptor(descriptor, access)
      file = File.new(descriptor, access)
    ensure
      close_descriptor(descriptor) unless file
    end

    private_class_method :open_descriptor, :wrap_descriptor, :close_descriptor
  end

  private_constant :PosixFilesystem
end
