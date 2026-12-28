# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'POSIX descriptor ownership' do
  before do
    skip 'Requires a POSIX filesystem' if Gem.win_platform?

    require 'irasutoya/image_staging'
  end

  let(:filesystem) { Irasutoya.const_get(:PosixFilesystem) }
  let(:staging) { Irasutoya.const_get(:ImageStaging) }

  {
    'destination inspection' => /^output$/,
    'permission probing' => /^\.irasuto-mode-/,
    'staging' => /^image$/
  }.each do |operation, pattern|
    it "closes the descriptor and preserves existing entries when File.new fails during #{operation}" do
      error = IOError.new('Failed to wrap descriptor')
      descriptor = nil
      allow(File).to receive(:new).and_call_original
      allow(filesystem).to receive(:openat).and_wrap_original do |openat, directory, entry, *args|
        result = openat.call(directory, entry, *args)
        if pattern.match?(entry) && result >= 0
          descriptor = result
          allow(File).to receive(:new).with(descriptor, anything).and_raise(error)
        end
        result
      end

      Dir.mktmpdir do |path|
        output = File.join(path, 'output')
        File.write(output, 'original') if pattern.match?('output')
        entries = Dir.children(path)
        expect { staging.publish(output) { |file| file.write('image') } }.to raise_error(error)
        expect { IO.for_fd(descriptor, autoclose: false) }.to raise_error(Errno::EBADF)
        expect(Dir.children(path)).to eq(entries)
        expect(File.read(output)).to eq('original') if entries.any?
      end
    end
  end

  it 'leaves an existing probe untouched when exclusive creation fails' do
    allow(Random).to receive(:urandom).and_call_original
    allow(Random).to receive(:urandom).with(16).and_return('a' * 16)
    Dir.mktmpdir do |path|
      probe = File.join(path, ".irasuto-mode-#{'61' * 16}")
      File.write(probe, 'original')
      expect { staging.publish(File.join(path, 'output')) { nil } }.to raise_error(Errno::EEXIST)
      expect(File.read(probe)).to eq('original')
      expect(Dir.children(path)).to eq([File.basename(probe)])
    end
  end

  it 'leaves a colliding staging entry untouched' do
    Dir.mktmpdir do |path|
      entry = File.join(path, staging::ENTRY)
      File.write(entry, 'original')
      File.open(path) do |directory|
        expect { staging.send(:with_staged_file, directory.fileno) { nil } }.to raise_error(Errno::EEXIST)
      end
      expect(File.read(entry)).to eq('original')
    end
  end

  it 'closes each successfully wrapped descriptor only through its File' do
    expect(filesystem).not_to receive(:close_descriptor)
    allow(File).to receive(:new).and_call_original
    expect(File).to receive(:new).with(Integer, anything).at_least(:once).and_wrap_original do |wrap, *args|
      wrap.call(*args).tap { |file| expect(file).to receive(:close).once.and_call_original }
    end

    Dir.mktmpdir do |path|
      output = File.join(path, 'output')
      staging.publish(output) { |file| file.write('original') }
      staging.publish(output) { |file| file.write('replacement') }
      expect(File.read(output)).to eq('replacement')
    end
  end
end
