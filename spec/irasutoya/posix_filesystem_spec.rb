# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'POSIX staging filesystem calls' do
  it 'lets another CRuby thread run while openat waits for a FIFO writer' do
    skip 'Requires CRuby and POSIX fork' unless RUBY_ENGINE == 'ruby' && Process.respond_to?(:fork)

    require 'irasutoya/posix_filesystem'

    Dir.mktmpdir do |path|
      fifo = File.join(path, 'image')
      File.mkfifo(fifo)
      expect_fifo_open_to_finish(path, fifo)
    end
  end

  it 'cleans up the staged file when an interrupt arrives during openat' do
    skip 'Requires a POSIX filesystem' if Gem.win_platform?

    require 'irasutoya/image_staging'

    filesystem = Irasutoya.const_get(:PosixFilesystem)
    staging = Irasutoya.const_get(:ImageStaging)
    publisher = Thread.current
    descriptor = nil
    allow(filesystem).to receive(:openat).and_wrap_original do |openat, directory, entry, *args|
      result = openat.call(directory, entry, *args)
      if entry == staging::ENTRY && result >= 0
        descriptor = result
        Thread.new { publisher.raise(IOError, 'Interrupted staging open') }.join
      end
      result
    end

    Dir.mktmpdir do |path|
      expect do
        staging.publish(File.join(path, 'output')) { |file| file.write('image') }
      end.to raise_error(IOError, 'Interrupted staging open')
      expect(Dir.children(path)).to be_empty
      expect { IO.for_fd(descriptor, autoclose: false) }.to raise_error(Errno::EBADF)
    end
  end

  def expect_fifo_open_to_finish(path, fifo)
    waiter = Process.detach(fork { open_fifo_with_ruby_writer(path, fifo) })
    expect(waiter.join(5)).to be_truthy, 'Another Ruby thread could not unblock openat'
    expect(waiter.value).to be_success
  ensure
    if waiter&.alive?
      Process.kill('KILL', waiter.pid)
      waiter.join
    end
  end

  def open_fifo_with_ruby_writer(path, fifo)
    filesystem = Irasutoya.const_get(:PosixFilesystem)
    File.open(path) do |directory|
      reader = Thread.new do
        descriptor = filesystem.openat(directory.fileno, 'image', File::RDONLY, :int, 0)
        raise SystemCallError.new('open FIFO', FFI.errno) if descriptor.negative?

        IO.new(descriptor).close
      end
      connect_fifo_writer(fifo)
      reader.value
    end
    exit! true
  end

  def connect_fifo_writer(fifo)
    File.open(fifo, File::WRONLY | File::NONBLOCK).close
  rescue Errno::ENXIO
    sleep 0.01
    retry
  end
end
