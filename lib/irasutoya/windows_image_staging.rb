# frozen_string_literal: true

require 'ffi'
require 'securerandom'

module Irasutoya
  module WindowsImageStaging # rubocop:disable Metrics/ModuleLength
    extend FFI::Library

    FILE_RENAME_INFORMATION = 10
    FILE_OPEN = 1
    FILE_ACCESS = 0x00110000 # SYNCHRONIZE | DELETE
    FILE_OPTIONS = 0x60 # FILE_SYNCHRONOUS_IO_NONALERT | FILE_NON_DIRECTORY_FILE
    DIRECTORY_ACCESS = 0x00130001 # SYNCHRONIZE | READ_CONTROL | DELETE | FILE_LIST_DIRECTORY
    SHARE_READ_WRITE = 3
    FILE_CREATE = 2
    DIRECTORY_OPTIONS = 0x21 # FILE_SYNCHRONOUS_IO_NONALERT | FILE_DIRECTORY_FILE
    OBJECT_FLAGS = 0x1040 # OBJ_DONT_REPARSE | OBJ_CASE_INSENSITIVE
    FILE_DISPOSITION_INFO = 4

    ffi_lib 'kernel32', 'ntdll'
    ffi_convention :stdcall
    attach_function :nt_create_file, :NtCreateFile,
                    %i[pointer uint32 pointer pointer pointer uint32 uint32 uint32 uint32 pointer uint32],
                    :int32, blocking: true
    attach_function :set_file_information, :SetFileInformationByHandle,
                    %i[intptr_t int pointer uint32], :int, blocking: true
    attach_function :close_handle, :CloseHandle, [:intptr_t], :int, blocking: true
    attach_function :nt_set_information_file, :NtSetInformationFile,
                    %i[intptr_t pointer buffer_in uint32 int], :int32, blocking: true
    attach_function :windows_error, :RtlNtStatusToDosError, [:int32], :uint32, blocking: false

    class UnicodeString < FFI::Struct
      layout :length, :uint16, :max_length, :uint16, :buffer, :pointer
    end

    class ObjectAttributes < FFI::Struct
      layout :length, :uint32, :root, :pointer, :name, :pointer, :flags, :uint32,
             :descriptor, :pointer, :quality_of_service, :pointer
    end
    private_constant :UnicodeString, :ObjectAttributes

    def self.publish(destination, &)
      check_destination(destination)
      directory = File.join(File.dirname(destination), ".irasuto-image-#{SecureRandom.hex(16)}")
      descriptor = WindowsStagingAccess.build
      with_locked_directory(directory, descriptor) do
        write_and_publish(File.join(directory, 'image'), destination, &)
      end
    ensure
      WindowsStagingAccess.local_free(descriptor) if descriptor
    end

    def self.with_locked_directory(path, descriptor)
      # @type var handle: Integer?
      handle = nil
      opened = Thread.handle_interrupt(Object => :never) { handle = create_locked_directory(path, descriptor) }
      WindowsStagingAccess.verify(opened, descriptor)
      yield
    ensure
      remove_locked_directory(handle) if handle
    end

    def self.create_locked_directory(path, descriptor)
      # FILE_CREATE acquires the non-delete-sharing handle in the same operation that creates the directory.
      open_handle(path, descriptor, DIRECTORY_ACCESS, FILE_CREATE, DIRECTORY_OPTIONS)
    end

    def self.open_handle(path, descriptor, access, disposition, options)
      name = object_name(path)
      attributes = object_attributes(name, descriptor)
      handle = FFI::MemoryPointer.new(:intptr_t, 1, true)
      io_status = FFI::MemoryPointer.new(:uintptr_t, 2, true)
      status = nt_create_file(handle, access, attributes.pointer, io_status, nil, 0,
                              SHARE_READ_WRITE, disposition, options, nil, 0)
      return handle.read(:intptr_t) unless status.negative?

      operation = descriptor ? 'create image staging directory' : 'open staged image'
      raise IOError, format("Could not #{operation} (NTSTATUS 0x%08X)", status & 0xffffffff)
    end

    def self.object_name(path)
      path_bytes = wide(native_path(path))
      name = UnicodeString.new
      name[:length] = path_bytes.bytesize - 2
      name[:max_length] = path_bytes.bytesize
      name[:buffer] = FFI::MemoryPointer.from_string(path_bytes)
      name
    end

    def self.object_attributes(name, descriptor)
      attributes = ObjectAttributes.new
      attributes[:length] = ObjectAttributes.size
      attributes[:name] = name.pointer
      attributes[:flags] = OBJECT_FLAGS
      attributes[:descriptor] = descriptor if descriptor
      attributes
    end

    def self.remove_locked_directory(handle)
      disposition = FFI::MemoryPointer.new(:uint8, 1, true)
      disposition.write_uint8(1)
      check(set_file_information(handle, FILE_DISPOSITION_INFO, disposition, 1), 'remove image staging directory')
    ensure
      close_handle(handle)
    end

    def self.write_and_publish(source, destination, &block)
      # @type var created: bool?
      # @type var status: Integer?
      created = status = nil
      result = File.open(source, File::RDWR | File::CREAT | File::EXCL | File::BINARY) do |file|
        created = true
        block.call(file)
      end
      moved = Thread.handle_interrupt(Object => :never) { status = publish_file(source, destination) }
      raise IOError, "Could not publish image (Windows error #{windows_error(moved)})" if moved.negative?

      result
    ensure
      File.unlink(source) if created && (status.nil? || status.negative?)
    end

    def self.wide(string)
      "#{string}\0".encode(Encoding::UTF_16LE).b
    end

    def self.publish_file(source, destination)
      check_destination(destination)
      handle = open_handle(source, nil, FILE_ACCESS, FILE_OPEN, FILE_OPTIONS)
      name = wide(native_path(destination))
      # FILE_RENAME_INFORMATION starts with a padded ReplaceIfExists flag, a null root handle and a byte count.
      info = [1, 0, name.bytesize - 2].pack('J2L<') + name
      io_status = FFI::MemoryPointer.new(:uintptr_t, 2, true)
      # NTSTATUS survives the GVL reacquisition that can clear MoveFileExW's last error.
      nt_set_information_file(handle, io_status, info, info.bytesize, FILE_RENAME_INFORMATION)
    ensure
      close_handle(handle) if handle
    end

    def self.check_destination(path)
      return if File.lstat(path).file?

      raise ArgumentError, 'Image download destination must be a regular file'
    rescue Errno::ENOENT
      nil
    end

    def self.native_path(path)
      native = path.tr('/', '\\')
      prefix = native.start_with?('\\\\') ? '\\??\\UNC\\' : '\\??\\'
      prefix + native.delete_prefix('\\\\')
    end

    def self.check(status, operation)
      return unless status.zero?

      # Reacquiring the GVL after a blocking call can clear GetLastError before FFI saves it.
      error = FFI.errno
      raise IOError, "Could not #{operation} (Windows error unavailable)" if error.zero?

      raise IOError, "Could not #{operation} (Windows error #{error})"
    end

    private_class_method :with_locked_directory, :create_locked_directory, :open_handle, :object_name,
                         :object_attributes, :remove_locked_directory, :write_and_publish, :wide, :publish_file,
                         :check_destination, :native_path, :check
  end

  module WindowsStagingAccess
    extend FFI::Library

    # Grant access to the directory owner and to each new file's creator.
    PRIVATE_DACL = 'D:P(A;;FA;;;OW)(A;OIIO;FA;;;CO)'
    FILE_OBJECT = 1
    DACL_SECURITY_INFORMATION = 4
    PERSISTENT_ACLS = 8

    ffi_lib 'kernel32', 'advapi32'
    ffi_convention :stdcall
    attach_function :convert_security_descriptor, :ConvertStringSecurityDescriptorToSecurityDescriptorW,
                    %i[buffer_in uint32 pointer pointer], :int, blocking: false
    attach_function :volume_information, :GetVolumeInformationByHandleW,
                    %i[intptr_t pointer uint32 pointer pointer pointer pointer uint32], :int, blocking: true
    attach_function :get_security_info, :GetSecurityInfo,
                    %i[intptr_t int uint32 pointer pointer pointer pointer pointer], :uint32, blocking: true
    attach_function :descriptor_to_string, :ConvertSecurityDescriptorToStringSecurityDescriptorW,
                    %i[pointer uint32 uint32 pointer pointer], :int, blocking: false
    attach_function :local_free, :LocalFree, [:pointer], :pointer, blocking: false

    def self.build
      storage = FFI::MemoryPointer.new(:pointer, 1, true)
      sddl = "#{PRIVATE_DACL}\0".encode(Encoding::UTF_16LE).b
      check(convert_security_descriptor(sddl, 1, storage, nil), 'build image staging security descriptor')
      storage.read_pointer
    end

    def self.verify(handle, expected)
      # @type var actual: FFI::Pointer?
      actual = nil
      verify_acl_support(handle)
      descriptor = Thread.handle_interrupt(Object => :never) { actual = read_security_descriptor(handle) }
      return if dacl_string(descriptor) == dacl_string(expected)

      raise IOError, 'Image staging directory does not have the expected private access control list'
    ensure
      local_free(actual) if actual
    end

    def self.read_security_descriptor(handle)
      storage = FFI::MemoryPointer.new(:pointer, 1, true)
      status = get_security_info(handle, FILE_OBJECT, DACL_SECURITY_INFORMATION, nil, nil, nil, nil, storage)
      raise IOError, "Could not read image staging permissions (Windows error #{status})" unless status.zero?

      storage.read_pointer
    end

    def self.verify_acl_support(handle)
      flags = FFI::MemoryPointer.new(:uint32, 1, true)
      check(volume_information(handle, nil, 0, nil, nil, flags, nil, 0), 'check image staging volume')
      return if flags.read_int.anybits?(PERSISTENT_ACLS)

      raise IOError, 'Image staging volume does not support access control lists'
    end

    def self.dacl_string(descriptor)
      storage = FFI::MemoryPointer.new(:pointer, 1, true)
      length = FFI::MemoryPointer.new(:uint32, 1, true)
      check(descriptor_to_string(descriptor, 1, DACL_SECURITY_INFORMATION, storage, length),
            'read image staging access control list')
      string = storage.read_pointer
      # Windows can mark the protected DACL as processed by automatic inheritance.
      string.read_bytes(length.read_int * 2).force_encoding(Encoding::UTF_16LE)
            .encode(Encoding::UTF_8).delete_suffix("\0").sub(/\AD:PAI/, 'D:P')
    ensure
      local_free(string) if string
    end

    def self.check(status, operation)
      return unless status.zero?

      raise IOError, "Could not #{operation} (Windows error #{FFI.errno})"
    end

    private_class_method :read_security_descriptor, :verify_acl_support, :dacl_string, :check
  end

  private_constant :WindowsImageStaging, :WindowsStagingAccess
end
