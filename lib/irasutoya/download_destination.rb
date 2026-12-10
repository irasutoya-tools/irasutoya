# frozen_string_literal: true

require_relative 'access_acl'

module Irasutoya
  class DownloadDestination
    LINUX_O_PATH = 0o10000000
    LOOKUP_FLAGS = File::NOFOLLOW | File::NONBLOCK
    STAT_FLAGS = LOOKUP_FLAGS | (AccessACL::LINUX ? LINUX_O_PATH : File::RDONLY)
    WRITE_FLAGS = LOOKUP_FLAGS | File::WRONLY
    # Search-only directory open flags from each platform's fcntl.h.
    DIRECTORY_SEARCH_FLAGS = {
      /darwin/ => 0x40100000,
      /freebsd/ => 0x00040000,
      /netbsd/ => 0x04200000, # O_EXEC | O_DIRECTORY
      /solaris|illumos/ => 0x00200000
    }.freeze

    attr_reader :name

    def self.open(path)
      parent = File.dirname(path)
      directory = open_directory(parent)
      raise Errno::ENOTDIR, parent unless directory.stat.directory?

      target = new(directory, File.basename(path))
      target.check
      yield target
    ensure
      directory&.close
    end

    def self.open_directory(path)
      File.open(path, STAT_FLAGS)
    rescue Errno::EACCES
      search_flags = DIRECTORY_SEARCH_FLAGS.find { |platform, _| platform.match?(RUBY_PLATFORM) }&.last
      raise unless search_flags

      File.open(path, LOOKUP_FLAGS | search_flags)
    end
    private_class_method :open_directory

    def initialize(directory, name)
      @directory = directory
      @name = name
    end

    def fileno
      @directory.fileno
    end

    def check
      file = open_for_stat
      verify_regular_file(file) if file
    ensure
      file&.close
    end

    def apply_permissions(source)
      check
      existing = open_existing(WRITE_FLAGS)
      return apply_creation_permissions(source) unless existing

      stat = verify_regular_file(existing)
      preserve_ownership(source, stat)
      AccessACL.preserve(existing, source, stat.mode & 0o777)
    ensure
      existing&.close
    end

    def cleanup_path(path)
      descriptor_path = "/proc/self/fd/#{fileno}"
      return path unless AccessACL::LINUX && File.directory?(descriptor_path)

      File.join(descriptor_path, File.basename(path))
    end

    private

    def open_for_stat
      open_existing(STAT_FLAGS)
    rescue Errno::EACCES
      raise if AccessACL::LINUX

      open_existing(WRITE_FLAGS)
    end

    def open_existing(flags)
      open_at(name, flags)
    rescue Errno::ENOENT
      nil
    rescue Errno::ELOOP, Errno::ENXIO, Errno::EOPNOTSUPP
      raise ArgumentError, 'Image download destination must be a regular file'
    end

    def verify_regular_file(file)
      stat = file.stat
      return stat if stat.file?

      raise ArgumentError, 'Image download destination must be a regular file'
    end

    def apply_creation_permissions(source)
      probe_name = ".irasuto-mode-#{Random.urandom(16).unpack1('H*')}"
      probe = open_at(probe_name, File::WRONLY | File::CREAT | File::EXCL, 0o666)
      AccessACL.preserve(probe, source, probe.stat.mode & 0o777)
    ensure
      probe&.close
      ImageStaging.unlinkat(fileno, probe_name, 0) if probe
    end

    def preserve_ownership(source, stat)
      replacement = source.stat
      uid = stat.uid if AccessACL::LINUX && replacement.uid != stat.uid
      gid = stat.gid if replacement.gid != stat.gid
      source.chown(uid, gid) if uid || gid
    end

    def open_at(entry, flags, mode = 0)
      descriptor = ImageStaging.openat(fileno, entry, flags, :int, mode)
      raise SystemCallError.new('open image destination entry', FFI.errno) if descriptor.negative?

      File.new(descriptor, flags & File::WRONLY)
    end
  end

  private_constant :DownloadDestination
end
