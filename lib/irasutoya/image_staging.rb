# frozen_string_literal: true

require 'tmpdir'
require_relative 'download_destination'
require_relative 'macos_staging_acl' if RUBY_PLATFORM.include?('darwin')
require_relative 'posix_filesystem'

module Irasutoya
  module ImageStaging
    ENTRY = 'image'
    OPEN_FLAGS = File::RDWR | File::CREAT | File::EXCL
    DIRECTORY_FLAGS = File::RDONLY | File::NOFOLLOW | File::NONBLOCK

    def self.publish(destination, &)
      DownloadDestination.open(destination) { |target| stage(File.dirname(destination), target, &) }
    end

    def self.stage(parent, target, &)
      path = Dir.mktmpdir('.irasuto-image-', target.staging_parent(parent))
      stat = File.lstat(path).tap { |entry| verify_private_directory(entry) }
      restore_owner_access(path, stat) unless stat.mode.allbits?(0o700)
      File.open(path, DIRECTORY_FLAGS) do |directory|
        secure_staging_directory(stat, directory)
        write_and_publish(directory.fileno, target, &)
      end
    ensure
      remove_directory(path, stat) if path && stat
    end

    def self.verify_private_directory(stat)
      return if stat.directory? && stat.uid == Process.euid && stat.mode.nobits?(0o077)

      raise IOError, 'Image staging directory is not private'
    end

    def self.restore_owner_access(path, stat)
      mode = (stat.mode & 0o7000) | 0o700
      return File.lchmod(mode, path) unless PosixFilesystem::LINUX

      # O_PATH pins the directory even when its owner has no read permission.
      File.open(path, PosixFilesystem::LINUX_O_PATH | File::NOFOLLOW) do |directory|
        verify_staging_identity(stat, directory.stat)
        chmod_linux_directory(directory.fileno, mode)
      end
    end

    def self.chmod_linux_directory(descriptor, mode)
      return if PosixFilesystem.fchmodat(descriptor, '', mode, PosixFilesystem::LINUX_AT_EMPTY_PATH).zero?

      errno = FFI.errno
      unsupported = [Errno::EINVAL::Errno, Errno::ENOSYS::Errno, Errno::EOPNOTSUPP::Errno]
      raise SystemCallError.new('restore image staging directory permissions', errno) unless unsupported.include?(errno)

      # Older libc and kernel combinations need the procfs descriptor path.
      File.chmod(mode, "/proc/self/fd/#{descriptor}")
    end

    def self.verify_staging_identity(expected, current)
      verify_private_directory(current)
      return if same_entry?(expected, current)

      raise IOError, 'Image staging directory was replaced'
    end

    def self.secure_staging_directory(expected, directory)
      verify_staging_identity(expected, directory.stat)
      MacOSStagingACL.secure(directory.fileno) if RUBY_PLATFORM.include?('darwin')
    end

    def self.write_and_publish(directory, target)
      with_staged_file(directory) do |file|
        result = yield file
        publish_entry(directory, target, file)
        result
      end
    end

    def self.with_staged_file(directory)
      # Record ownership before a queued interrupt can run the cleanup.
      # @type var descriptor: Integer?
      # @type var file: File?
      descriptor = file = nil
      staged_file = Thread.handle_interrupt(Object => :never) do
        opened = descriptor = PosixFilesystem.openat(directory, ENTRY, OPEN_FLAGS, :int, 0o600)
        raise SystemCallError.new('create image staging file', FFI.errno) if opened.negative?

        file = File.new(opened, 'r+b')
      end
      yield staged_file
    ensure
      file&.close
      PosixFilesystem.unlinkat(directory, ENTRY, 0) if descriptor && descriptor >= 0
    end

    def self.publish_entry(directory, target, file)
      target.apply_permissions(file)
      status = PosixFilesystem.renameat(directory, ENTRY, target.fileno, target.name)
      raise SystemCallError.new('publish image', FFI.errno) unless status.zero?
    end

    def self.remove_directory(path, stat)
      current = File.lstat(path)
      Dir.rmdir(path) if same_entry?(stat, current)
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ENOTEMPTY
      nil
    end

    def self.same_entry?(expected, current)
      current.dev == expected.dev && current.ino == expected.ino
    end

    private_class_method :stage, :verify_private_directory, :restore_owner_access, :chmod_linux_directory,
                         :verify_staging_identity, :secure_staging_directory, :write_and_publish, :with_staged_file,
                         :publish_entry, :remove_directory, :same_entry?
  end

  private_constant :ImageStaging
end
