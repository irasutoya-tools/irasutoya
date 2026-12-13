# frozen_string_literal: true

require 'ffi'

module Irasutoya
  module MacOSStagingACL
    extend FFI::Library

    ffi_lib [FFI::Library::LIBC]
    attach_function :acl_get_fd, :acl_get_fd, [:int], :pointer, blocking: true
    attach_function :acl_set_fd, :acl_set_fd, %i[int pointer], :int, blocking: true
    attach_function :acl_init, :acl_init, [:int], :pointer, blocking: false
    attach_function :acl_size, :acl_size, [:pointer], :ssize_t, blocking: false
    attach_function :acl_free, :acl_free, [:pointer], :int, blocking: false

    def self.copy(existing, replacement)
      # @type var acl: FFI::Pointer?
      acl = nil
      current = Thread.handle_interrupt(Object => :never) { acl = read(existing) }
      return unless current
      return if acl_set_fd(replacement, current).zero?

      raise SystemCallError.new('set replacement access ACL', FFI.errno)
    ensure
      acl_free(acl) if acl
    end

    def self.secure(descriptor)
      return unless read_size(descriptor)

      empty_size = clear(descriptor)
      current_size = read_size(descriptor)
      # Darwin's external ACL size grows with each entry.
      return if current_size.nil? || current_size == empty_size

      raise IOError, 'Image staging directory has access ACL entries'
    end

    def self.clear(descriptor)
      empty = acl_init(0)
      raise SystemCallError.new('allocate empty image staging ACL', FFI.errno) if empty.null?

      raise SystemCallError.new('clear image staging ACL', FFI.errno) unless acl_set_fd(descriptor, empty).zero?

      checked_size(empty)
    ensure
      acl_free(empty) if empty && !empty.null?
    end

    def self.read_size(descriptor)
      # @type var acl: FFI::Pointer?
      acl = nil
      current = Thread.handle_interrupt(Object => :never) { acl = read(descriptor) }
      checked_size(current) if current
    ensure
      acl_free(acl) if acl
    end

    def self.read(descriptor)
      acl = acl_get_fd(descriptor)
      return acl unless acl.null?

      errno = FFI.errno
      return if errno == Errno::ENOENT::Errno

      raise SystemCallError.new('read access ACL', errno)
    end

    def self.checked_size(acl)
      size = acl_size(acl)
      raise SystemCallError.new('measure image staging ACL', FFI.errno) if size.negative?

      size
    end

    private_class_method :clear, :read_size, :read, :checked_size
  end

  private_constant :MacOSStagingACL
end
