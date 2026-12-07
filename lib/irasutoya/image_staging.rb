# frozen_string_literal: true

require 'ffi'
require 'tmpdir'

module Irasutoya
  module ImageStaging
    extend FFI::Library

    ENTRY = 'image'
    OPEN_FLAGS = File::RDWR | File::CREAT | File::EXCL

    ffi_lib [FFI::Library::LIBC]
    attach_function :openat, :openat, %i[int string int varargs], :int, blocking: false
    attach_function :renameat, :renameat, %i[int string int string], :int, blocking: false
    attach_function :unlinkat, :unlinkat, %i[int string int], :int, blocking: false

    def self.publish(destination, &block)
      # @type var stat: File::Stat?
      stat = nil
      path = Dir.mktmpdir('.irasuto-image-', File.dirname(destination))
      File.open(path, File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |directory|
        metadata = directory.stat
        verify_private_directory(metadata)
        stat = metadata
        write_and_publish(directory.fileno, destination, &block)
      end
    ensure
      remove_directory(path, stat) if path && stat
    end

    def self.verify_private_directory(stat)
      return if stat.directory? && stat.uid == Process.euid && stat.mode.nobits?(0o077)

      raise IOError, 'Image staging directory is not private'
    end

    def self.write_and_publish(directory, destination)
      descriptor = openat(directory, ENTRY, OPEN_FLAGS, :int, 0o600)
      raise SystemCallError.new('create image staging file', FFI.errno) if descriptor.negative?

      file = File.new(descriptor, 'r+b')
      result = yield file
      # The directory descriptor keeps the source anchored if its pathname is moved.
      status = renameat(directory, ENTRY, directory, destination)
      raise SystemCallError.new('publish image', FFI.errno) unless status.zero?

      result
    ensure
      file&.close
      unlinkat(directory, ENTRY, 0) if descriptor && descriptor >= 0
    end

    def self.remove_directory(path, stat)
      current = File.lstat(path)
      Dir.rmdir(path) if current.dev == stat.dev && current.ino == stat.ino
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ENOTEMPTY
      nil
    end

    private_class_method :verify_private_directory, :write_and_publish, :remove_directory
  end

  private_constant :ImageStaging
end
