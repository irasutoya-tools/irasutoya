# frozen_string_literal: true

require 'irasutoya/decoder_library'

RSpec.describe Irasutoya.const_get(:DecoderLibrary) do
  let(:target) { Module.new.extend(FFI::Library) }
  let(:exports) do
    {
      start: [:StartDecoder, [], :pointer],
      decode: [:DecodeImage, %i[pointer buffer_in size_t], :int]
    }
  end

  def bind_decoder
    described_class.bind(target, names: %w[libdecoder.so decoder], windows_names: %w[decoder.dll], exports: exports)
  end

  it 'attaches every export as a blocking function outside Windows' do
    allow(Gem).to receive(:win_platform?).and_return(false)
    expect(target).to receive(:ffi_lib).with(%w[libdecoder.so decoder])
    exports.each do |method, (symbol, arguments, result)|
      expect(target).to receive(:attach_function).with(method, symbol, arguments, result, blocking: true)
    end

    bind_decoder
  end

  it 'resolves the same exports as blocking functions through the trusted Windows loader' do
    library = windows_library
    allow(Gem).to receive(:win_platform?).and_return(true)
    handle = double('library handle', null?: false)
    path = "#{File.join(RbConfig::CONFIG.fetch('bindir'), 'decoder.dll').tr('/', '\\')}\0".encode(Encoding::UTF_16LE).b
    expect(library).to receive(:load_library).with(path, nil, 0x900).and_return(handle)
    exports.each_value do |symbol, arguments, result|
      address = double('function address', null?: false)
      expect(library).to receive(:get_proc_address).with(handle, symbol.to_s).and_return(address)
      expect(FFI::Function).to receive(:new).with(result, arguments, address, blocking: true)
                                            .and_return(double('function', call: symbol))
    end

    bind_decoder
    expect(target.start).to eq(:StartDecoder)
    expect(target.decode).to eq(:DecodeImage)
  end

  def windows_library
    library = stub_const('Irasutoya::WindowsDecoderLibrary', Module.new)
    allow(library).to receive_messages(ffi_lib: nil, ffi_convention: nil)
    allow(library).to receive(:attach_function) do |name, *|
      library.define_singleton_method(name) { raise 'Unexpected native call' }
    end
    load 'irasutoya/windows_decoder_library.rb'
    allow(described_class).to receive(:require_relative).with('windows_decoder_library')
    library
  end
end
