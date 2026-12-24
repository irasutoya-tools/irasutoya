# frozen_string_literal: true

require 'open3'
require 'tmpdir'

RSpec.describe 'Image downloads with macOS ACLs' do
  let(:png) { File.binread('spec/files/images/pixel.png') }
  let(:illustration) do
    Irasutoya::Irasuto.new(
      url: 'https://www.irasutoya.com/2014/03/blog-post.html',
      title: 'Title',
      description: 'Description',
      image_urls: ['https://images.example/image.png']
    )
  end

  before { skip 'macOS only' unless RUBY_PLATFORM.include?('darwin') }

  it 'frees the replacement ACL source when the read is interrupted' do
    require_relative '../../lib/irasutoya/macos_staging_acl'

    acl = Irasutoya.const_get(:MacOSStagingACL)
    pointer = FFI::MemoryPointer.new(:char)
    expect(acl).to receive(:acl_get_fd).with(1) do
      Thread.current.raise(Interrupt)
      pointer
    end
    expect(acl).to receive(:acl_free).with(pointer)
    expect(acl).not_to receive(:acl_set_fd)

    expect { acl.copy(1, 2) }.to raise_error(Interrupt)
  end

  it 'replaces a write-only image without read access to its parent directory' do
    with_traversable_parent do |destination, parent|
      File.binwrite(destination, 'existing image')
      File.chmod(0o200, destination)
      File.chmod(0o300, parent)
      skip 'Process can bypass read permissions' if File.readable?(parent) || File.readable?(destination)

      stub_image_download
      expect(illustration.download_image(destination)).to eq(png.bytesize)
      expect(File.stat(destination).mode & 0o777).to eq(0o200)
      File.chmod(0o600, destination)
      expect(File.binread(destination)).to eq(png)
    ensure
      File.chmod(0o700, parent)
    end
  end

  it 'preserves an explicit read denial when replacing a 0644 image' do
    require_second_account
    with_traversable_parent do |destination, _parent|
      File.binwrite(destination, 'existing image')
      File.chmod(0o644, destination)
      output, status = read_as_nobody(destination)
      expect(status).to be_success, output
      add_acl(destination, 'user:nobody deny read')
      expect_read_denied(destination)
      stub_image_download

      expect(illustration.download_image(destination)).to eq(png.bytesize)
      expect(File.stat(destination).mode & 0o777).to eq(0o644)
      expect(File.binread(destination)).to eq(png)
      expect_read_denied(destination)
    end
  end

  it 'publishes a new image with the same inherited access and mode as a regular sibling' do
    require_second_account
    with_traversable_parent do |destination, parent|
      add_acl(parent, 'user:nobody deny read,file_inherit')
      sibling = File.join(parent, 'sibling')
      original_umask = File.umask(0o022)
      stub_image_download

      File.binwrite(sibling, png)
      expect_read_denied(sibling)
      expect(illustration.download_image(destination)).to eq(png.bytesize)
      expect(File.binread(destination)).to eq(png)
      expect(File.stat(destination).mode & 0o777).to eq(File.stat(sibling).mode & 0o777)
      expect_read_denied(destination)
      expect(Dir.children(parent)).to contain_exactly('image.png', 'sibling')
    ensure
      File.umask(original_umask) if original_umask
    end
  end

  it 'leaves the existing image intact when applying its ACL fails' do
    with_traversable_parent do |destination, parent|
      File.binwrite(destination, 'existing image')
      add_acl(destination, 'user:nobody deny read')
      original = File.stat(destination)
      stub_image_download do
        acl = Irasutoya.const_get(:MacOSStagingACL)
        expect(acl).to receive(:acl_set_fd) do
          allow(FFI).to receive(:errno).and_return(Errno::EPERM::Errno)
          -1
        end
      end

      expect { illustration.download_image(destination) }.to raise_error(Errno::EPERM, /set replacement access ACL/)
      expect(File.stat(destination).ino).to eq(original.ino)
      expect(File.binread(destination)).to eq('existing image')
      expect(Dir.children(parent)).to eq(['image.png'])
    end
  end

  it 'prevents a second account from reading staged bytes while streaming is paused' do
    require_second_account

    with_inheritable_acl do |destination, parent|
      bytes = 'unvalidated image' * 4096
      probe = File.join(parent, 'probe')
      Dir.mkdir(probe, 0o700)
      control = File.join(probe, 'image')
      File.write(control, bytes, perm: 0o600)
      output, status = read_as_nobody(control)
      expect(status).to be_success, output
      expect(output).to eq(bytes)

      expect(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
        write.call(bytes)
        staged = Dir.glob(File.join(parent, '.irasuto-image-*', 'image')).fetch(0)
        expect(File.binread(staged)).to eq(bytes)
        expect_read_denied(staged)
        raise IOError, 'Interrupted download'
      end

      expect { illustration.download_image(destination) }.to raise_error(IOError, 'Interrupted download')
      expect(File.binread(destination)).to eq('existing image')
      expect(Dir.children(parent)).to contain_exactly('image.png', 'probe')
    end
  end

  it 'preserves the existing destination when clearing the staging ACL fails' do
    with_inheritable_acl do |destination, parent|
      original = File.stat(destination)
      acl = Irasutoya.const_get(:MacOSStagingACL)
      expect(acl).to receive(:acl_set_fd).and_return(-1)
      allow(FFI).to receive(:errno).and_return(Errno::EPERM::Errno)
      expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

      expect { illustration.download_image(destination) }.to raise_error(Errno::EPERM, /clear image staging ACL/)
      expect(File.stat(destination).ino).to eq(original.ino)
      expect(File.binread(destination)).to eq('existing image')
      expect(Dir.children(parent)).to eq(['image.png'])
    end
  end

  it 'aborts before streaming when the staging ACL still grants access after clearing' do
    with_inheritable_acl do |destination, parent|
      acl = Irasutoya.const_get(:MacOSStagingACL)
      expect(acl).to receive(:acl_set_fd).and_return(0)
      expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

      expect { illustration.download_image(destination) }.to raise_error(IOError, /staging directory has access ACL/)
      expect(File.binread(destination)).to eq('existing image')
      expect(Dir.children(parent)).to eq(['image.png'])
    end
  end

  def with_inheritable_acl
    Dir.mktmpdir('irasuto-macos-acl-', '/private/tmp') do |parent|
      destination = File.join(parent, 'image.png')
      File.binwrite(destination, 'existing image')
      add_acl(parent, 'user:nobody allow list,search,file_inherit,directory_inherit')
      yield destination, parent
    end
  end

  def with_traversable_parent
    Dir.mktmpdir('irasuto-macos-acl-', '/private/tmp') do |parent|
      File.chmod(0o755, parent)
      yield File.join(parent, 'image.png'), parent
    end
  end

  def add_acl(path, entry)
    output, status = Open3.capture2e('/bin/chmod', '+a', entry, path)
    expect(status).to be_success, output
  end

  def stub_image_download
    allow(Irasutoya::ResponseFetcher).to receive(:stream) do |*, &write|
      write.call(png)
      yield if block_given?
      png.bytesize
    end
  end

  def require_second_account
    skip 'Requires passwordless sudo to nobody' unless system('/usr/bin/sudo', '-n', '-u', 'nobody', '/usr/bin/true')
  end

  def expect_read_denied(path)
    output, status = read_as_nobody(path)
    expect(status.exitstatus).to eq(1), output
    expect(output).to include('Permission denied')
  end

  def read_as_nobody(path)
    Open3.capture2e({ 'LC_ALL' => 'C' }, '/usr/bin/sudo', '-n', '-u', 'nobody', '/bin/cat', path)
  end
end
