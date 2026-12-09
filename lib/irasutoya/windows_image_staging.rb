# frozen_string_literal: true

require 'ffi'
require 'securerandom'

module Irasutoya
  module WindowsImageStaging
    extend FFI::Library

    # Grant access to the directory owner and to each new file's creator.
    PRIVATE_DACL = 'D:P(A;;FA;;;OW)(A;OIIO;FA;;;CO)'
    REPLACE_EXISTING = 1
    FILE_LIST_DIRECTORY = 1
    SHARE_READ_WRITE = 3
    OPEN_EXISTING = 3
    BACKUP_SEMANTICS = 0x02000000
    PERSISTENT_ACLS = 8
    INVALID_HANDLE = -1

    ffi_lib 'kernel32', 'advapi32'
    ffi_convention :stdcall
    attach_function :create_directory, :CreateDirectoryW, %i[buffer_in pointer], :int, blocking: false
    attach_function :open_directory, :CreateFileW,
                    %i[buffer_in uint32 uint32 pointer uint32 uint32 pointer], :intptr_t, blocking: false
    attach_function :volume_information, :GetVolumeInformationByHandleW,
                    %i[intptr_t pointer uint32 pointer pointer pointer pointer uint32], :int, blocking: false
    attach_function :close_handle, :CloseHandle, [:intptr_t], :int, blocking: false
    attach_function :move_file, :MoveFileExW, %i[buffer_in buffer_in uint32], :int, blocking: false
    attach_function :convert_security_descriptor, :ConvertStringSecurityDescriptorToSecurityDescriptorW,
                    %i[buffer_in uint32 pointer pointer], :int, blocking: false
    attach_function :local_free, :LocalFree, [:pointer], :pointer, blocking: false

    class SecurityAttributes < FFI::Struct
      layout :length, :uint32, :descriptor, :pointer, :inherit_handle, :int
    end
    private_constant :SecurityAttributes

    def self.publish(destination, &block)
      directory = File.join(File.dirname(destination), ".irasuto-image-#{SecureRandom.hex(16)}")
      create_private_directory(directory)
      begin
        with_locked_directory(directory) do
          write_and_publish(File.join(directory, 'image'), destination, &block)
        end
      ensure
        Dir.rmdir(directory)
      end
    end

    def self.create_private_directory(path)
      storage = FFI::MemoryPointer.new(:pointer, 1, true)
      check(convert_security_descriptor(wide(PRIVATE_DACL), 1, storage, nil), 'build image staging security descriptor')
      descriptor = storage.read_pointer
      attributes = SecurityAttributes.new
      attributes[:length] = SecurityAttributes.size
      attributes[:descriptor] = descriptor
      attributes[:inherit_handle] = 0
      check(create_directory(wide_path(path), attributes.pointer), 'create image staging directory')
    ensure
      local_free(descriptor) if descriptor
    end

    def self.with_locked_directory(path)
      # Keep other processes from renaming the staging directory while it is in use.
      handle = open_directory(wide_path(path), FILE_LIST_DIRECTORY, SHARE_READ_WRITE, nil,
                              OPEN_EXISTING, BACKUP_SEMANTICS, nil)
      check(0, 'open image staging directory') if handle == INVALID_HANDLE
      verify_acl_support(handle)
      yield
    ensure
      close_handle(handle) if handle && handle != INVALID_HANDLE
    end

    def self.verify_acl_support(handle)
      flags = FFI::MemoryPointer.new(:uint32, 1, true)
      check(volume_information(handle, nil, 0, nil, nil, flags, nil, 0), 'check image staging volume')
      return if flags.read_int.anybits?(PERSISTENT_ACLS)

      raise IOError, 'Image staging volume does not support access control lists'
    end

    def self.write_and_publish(source, destination, &block)
      created = false
      result = File.open(source, File::RDWR | File::CREAT | File::EXCL | File::BINARY) do |file|
        created = true
        block.call(file)
      end
      check(move_file(wide_path(source), wide_path(destination), REPLACE_EXISTING), 'publish image')
      created = false
      result
    ensure
      File.unlink(source) if created
    end

    def self.wide(string)
      "#{string}\0".encode(Encoding::UTF_16LE).b
    end

    def self.wide_path(path)
      native = path.tr('/', '\\')
      prefix = native.start_with?('\\\\') ? '\\\\?\\UNC\\' : '\\\\?\\'
      wide(prefix + native.delete_prefix('\\\\'))
    end

    def self.check(status, operation)
      return unless status.zero?

      raise IOError, "Could not #{operation} (Windows error #{FFI.errno})"
    end

    private_class_method :create_private_directory, :with_locked_directory, :verify_acl_support,
                         :write_and_publish, :wide, :wide_path, :check
  end

  private_constant :WindowsImageStaging
end
