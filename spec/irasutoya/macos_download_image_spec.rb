# frozen_string_literal: true

require 'open3'
require 'tmpdir'

RSpec.describe 'Image downloads with macOS inherited ACLs' do
  let(:illustration) do
    Irasutoya::Irasuto.new(
      url: 'https://www.irasutoya.com/2014/03/blog-post.html',
      title: 'Title',
      description: 'Description',
      image_urls: ['https://images.example/image.png']
    )
  end

  before { skip 'macOS only' unless RUBY_PLATFORM.include?('darwin') }

  it 'prevents a second account from reading staged bytes while streaming is paused' do
    skip 'Requires passwordless sudo to nobody' unless system('/usr/bin/sudo', '-n', '-u', 'nobody', '/usr/bin/true')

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
        output, status = read_as_nobody(staged)
        expect(status.exitstatus).to eq(1), output
        expect(output).to include('Permission denied')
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
      entry = 'user:nobody allow list,search,file_inherit,directory_inherit'
      output, status = Open3.capture2e('/bin/chmod', '+a', entry, parent)
      expect(status).to be_success, output
      yield destination, parent
    end
  end

  def read_as_nobody(path)
    Open3.capture2e({ 'LC_ALL' => 'C' }, '/usr/bin/sudo', '-n', '-u', 'nobody', '/bin/cat', path)
  end
end
