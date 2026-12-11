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
    attach_function :openat, :openat, %i[int string int varargs], :int, blocking: false
    attach_function :renameat, :renameat, %i[int string int string], :int, blocking: false
    attach_function :unlinkat, :unlinkat, %i[int string int], :int, blocking: false
    attach_function :fchmodat, :fchmodat, %i[int string uint int], :int, blocking: false if LINUX
  end

  private_constant :PosixFilesystem
end
