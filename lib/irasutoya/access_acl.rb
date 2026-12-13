# frozen_string_literal: true

require 'ffi'
require_relative 'macos_staging_acl' if RUBY_PLATFORM.include?('darwin')

module Irasutoya
  module AccessACL
    extend FFI::Library

    LINUX = RUBY_PLATFORM.include?('linux')
    ATTRIBUTE = 'system.posix_acl_access'
    MAX_ATTRIBUTE_BYTES = 65_536
    if LINUX
      ABSENT_ERRORS = [Errno::ENODATA::Errno, Errno::ENOTSUP::Errno].freeze

      ffi_lib [FFI::Library::LIBC]
      attach_function :fgetxattr, :fgetxattr, %i[int string pointer size_t], :ssize_t, blocking: true
      attach_function :fsetxattr, :fsetxattr, %i[int string pointer size_t int], :int, blocking: true
      attach_function :fremovexattr, :fremovexattr, %i[int string], :int, blocking: true
    end

    def self.preserve(existing, replacement, mode)
      # On Linux, setting the access ACL also sets the corresponding mode bits.
      return if LINUX && copy_extended?(existing, replacement)

      replacement.chmod(mode)
      MacOSStagingACL.copy(existing.fileno, replacement.fileno) if RUBY_PLATFORM.include?('darwin')
    end

    def self.copy_extended?(existing, replacement)
      FFI::MemoryPointer.new(:char, MAX_ATTRIBUTE_BYTES, false) do |buffer|
        size = read_acl(existing, buffer)
        if size
          write_acl(replacement, buffer, size)
          return true
        end
      end
      clear_inherited(replacement)
      false
    end

    def self.read_acl(existing, buffer)
      size = fgetxattr(existing.fileno, ATTRIBUTE, buffer, MAX_ATTRIBUTE_BYTES)
      return size unless size.negative?

      raise_unless_absent('read destination access ACL')
      nil
    end

    def self.clear_inherited(replacement)
      return if fremovexattr(replacement.fileno, ATTRIBUTE).zero?

      raise_unless_absent('clear inherited access ACL')
    end

    def self.write_acl(replacement, buffer, size)
      return if fsetxattr(replacement.fileno, ATTRIBUTE, buffer, size, 0).zero?

      raise SystemCallError.new('set replacement access ACL', FFI.errno)
    end

    def self.raise_unless_absent(operation)
      errno = FFI.errno
      return if ABSENT_ERRORS.include?(errno)

      raise SystemCallError.new(operation, errno)
    end

    private_class_method :copy_extended?, :read_acl, :clear_inherited, :write_acl, :raise_unless_absent
  end

  private_constant :AccessACL
end
