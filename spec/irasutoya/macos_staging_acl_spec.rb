# frozen_string_literal: true

RSpec.describe 'macOS ACL pointer ownership' do
  before { skip 'macOS only' unless RUBY_PLATFORM.include?('darwin') }

  let(:acl) do
    require_relative '../../lib/irasutoya/macos_staging_acl'
    Irasutoya.const_get(:MacOSStagingACL)
  end
  let(:pointer) { FFI::MemoryPointer.new(:char) }

  shared_examples 'an ACL read' do
    it 'frees the pointer before propagating a queued interrupt' do
      expect(acl).to receive(:acl_get_fd).with(1) do
        Thread.current.raise(Interrupt)
        pointer
      end
      expect(acl).to receive(:acl_free).with(pointer).once
      expect(acl).not_to receive(:acl_set_fd)
      expect(acl).not_to receive(:acl_size)

      expect { operation }.to raise_error(Interrupt)
    end

    it 'skips the operation and cleanup when the ACL is absent' do
      expect(acl).to receive(:acl_get_fd).with(1).and_return(FFI::Pointer::NULL)
      allow(FFI).to receive(:errno).and_return(Errno::ENOENT::Errno)
      expect(acl).not_to receive(:acl_free)
      expect(acl).not_to receive(:acl_set_fd)
      expect(acl).not_to receive(:acl_size)

      expect(operation).to be_nil
    end
  end

  context 'when copying an ACL' do
    subject(:operation) { acl.copy(1, 2) }

    include_examples 'an ACL read'

    it 'frees the source after applying it' do
      expect(acl).to receive(:acl_get_fd).with(1).and_return(pointer)
      expect(acl).to receive(:acl_set_fd).with(2, pointer).ordered.and_return(0)
      expect(acl).to receive(:acl_free).with(pointer).once.ordered

      operation
    end

    it 'frees the source if applying it fails' do
      expect(acl).to receive(:acl_get_fd).with(1).and_return(pointer)
      expect(acl).to receive(:acl_set_fd).with(2, pointer).and_return(-1)
      allow(FFI).to receive(:errno).and_return(Errno::EPERM::Errno)
      expect(acl).to receive(:acl_free).with(pointer).once

      expect { operation }.to raise_error(Errno::EPERM)
    end
  end

  context 'when measuring an ACL' do
    subject(:operation) { acl.secure(1) }

    include_examples 'an ACL read'

    it 'frees each ACL after measuring it' do
      verified = FFI::MemoryPointer.new(:char)
      expect(acl).to receive(:acl_get_fd).with(1).twice.and_return(pointer, verified)
      expect(acl).to receive(:acl_size).with(pointer).ordered.and_return(16)
      expect(acl).to receive(:acl_free).with(pointer).once.ordered
      expect(acl).to receive(:clear).with(1).ordered.and_return(8)
      expect(acl).to receive(:acl_size).with(verified).ordered.and_return(8)
      expect(acl).to receive(:acl_free).with(verified).once.ordered

      operation
    end

    it 'frees the pointer if measurement fails' do
      expect(acl).to receive(:acl_get_fd).with(1).and_return(pointer)
      expect(acl).to receive(:acl_size).with(pointer).and_return(-1)
      allow(FFI).to receive(:errno).and_return(Errno::EINVAL::Errno)
      expect(acl).to receive(:acl_free).with(pointer).once

      expect { operation }.to raise_error(Errno::EINVAL)
    end
  end
end
