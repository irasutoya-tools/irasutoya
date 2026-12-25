# frozen_string_literal: true

require 'tmpdir'

RSpec.describe 'Image downloads on native Windows' do
  let(:url) { 'https://images.example/image.png' }
  let(:png) { File.binread('spec/files/images/pixel.png') }
  let(:illustration) do
    Irasutoya::Irasuto.new(url: 'https://www.irasutoya.com/', title: 'Image', description: '', image_urls: [url])
  end

  before { skip 'Requires native Windows Ruby' unless Gem.win_platform? }

  around do |example|
    Dir.mktmpdir do |directory|
      @directory = directory
      @destination = File.join(directory, 'イラスト.png')
      example.run
    end
  end

  it 'creates a new destination and removes its staging directory' do
    stub_download(png)

    expect(illustration.download_image(@destination)).to eq(png.bytesize)
    expect(File.binread(@destination)).to eq(png)
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'replaces an existing regular file after validating the response' do
    File.binwrite(@destination, 'existing image')
    stub_download(png) { expect(File.binread(@destination)).to eq('existing image') }

    expect(illustration.download_image(@destination)).to eq(png.bytesize)
    expect(File.binread(@destination)).to eq(png)
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'preserves the existing destination and removes staging when validation fails' do
    File.binwrite(@destination, 'existing image')
    stub_download(png.byteslice(0...-1))

    expect { illustration.download_image(@destination) }.to raise_error(IOError, /not a supported image/)
    expect(File.binread(@destination)).to eq('existing image')
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'preserves the existing destination and removes staging when streaming fails' do
    File.binwrite(@destination, 'existing image')
    stub_download(png.byteslice(0, 16)) { raise Timeout::Error, 'Download timed out' }

    expect { illustration.download_image(@destination) }.to raise_error(Timeout::Error)
    expect(File.binread(@destination)).to eq('existing image')
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'rejects an existing directory before invoking the staged writer' do
    require 'irasutoya/windows_image_staging'
    staging = Irasutoya.const_get(:WindowsImageStaging, false)
    Dir.mkdir(@destination)
    expect(staging).not_to receive(:nt_set_information_file)

    expect do
      staging.publish(@destination) { raise 'Writer must not run' }
    end.to raise_error(ArgumentError, /destination must be a regular file/)
    expect(File.directory?(@destination)).to be(true)
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'rejects a directory created during writing without attempting replacement and removes staging' do
    require 'irasutoya/windows_image_staging'
    staging = Irasutoya.const_get(:WindowsImageStaging, false)
    expect(staging).not_to receive(:nt_set_information_file)

    expect do
      staging.publish(@destination) do |file|
        file.write(png)
        Dir.mkdir(@destination)
      end
    end.to raise_error(ArgumentError, /destination must be a regular file/)
    expect(File.directory?(@destination)).to be(true)
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'reports the native error and removes staging when publication fails' do
    require 'irasutoya/windows_image_staging'
    staging = Irasutoya.const_get(:WindowsImageStaging, false)
    allow(staging).to receive(:nt_set_information_file).and_wrap_original do |move, *arguments|
      Dir.mkdir(@destination)
      move.call(*arguments)
    end

    expect do
      staging.publish(@destination) { |file| file.write(png) }
    end.to raise_error(IOError, /Could not publish image \(Windows error [1-9]\d*\)/)
    expect(File.directory?(@destination)).to be(true)
    expect(Dir.children(@directory)).to eq(['イラスト.png'])
  end

  it 'maps a failed rename status even after closing the staged image handle' do
    require 'irasutoya/windows_image_staging'
    staging = Irasutoya.const_get(:WindowsImageStaging, false)
    allow(staging).to receive(:nt_set_information_file).and_return(-1_073_741_790) # STATUS_ACCESS_DENIED
    File.binwrite(@destination, 'existing image')

    expect do
      staging.publish(@destination) { |file| file.write(png) }
    end.to raise_error(IOError, 'Could not publish image (Windows error 5)')
    expect(File.binread(@destination)).to eq('existing image')
    expect(Dir.children(@directory)).to eq([File.basename(@destination)])
  end

  { 5 => '5', 0 => 'unavailable' }.each do |code, detail|
    it "reports Windows error #{detail} when volume information fails with saved error #{code}" do
      require 'irasutoya/windows_image_staging'
      access = Irasutoya.const_get(:WindowsStagingAccess, false)
      allow(access).to receive(:volume_information).and_return(0)
      allow(FFI).to receive(:errno).and_return(code)
      expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

      expect do
        illustration.download_image(@destination)
      end.to raise_error(IOError, "Could not check image staging volume (Windows error #{detail})")
      expect(Dir.children(@directory)).to be_empty
    end

    it "reports Windows error #{detail} when staging removal fails with saved error #{code}" do
      require 'irasutoya/windows_image_staging'
      staging = Irasutoya.const_get(:WindowsImageStaging, false)
      allow(staging).to receive(:set_file_information).and_return(0)
      allow(FFI).to receive(:errno).and_return(code)

      expect do
        staging.publish(@destination) { |file| file.write(png) }
      end.to raise_error(IOError, "Could not remove image staging directory (Windows error #{detail})")
      expect(File.binread(@destination)).to eq(png)
    end
  end

  it 'rejects a staging name that already exists without writing to or removing it' do
    allow(SecureRandom).to receive(:hex).and_call_original
    allow(SecureRandom).to receive(:hex).with(16).and_return('occupied')
    staging = File.join(@directory, '.irasuto-image-occupied')
    Dir.mkdir(staging)
    expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

    expect { illustration.download_image(@destination) }.to raise_error(IOError, /create image staging directory/)
    expect(Dir.children(staging)).to be_empty
    expect(Dir.children(@directory)).to eq(['.irasuto-image-occupied'])
  end

  it 'rejects altered staging permissions before streaming and removes the staging directory' do
    require 'irasutoya/windows_image_staging'
    staging = Irasutoya.const_get(:WindowsStagingAccess, false)
    allow(staging).to receive(:get_security_info).and_wrap_original do |_original, *arguments|
      permissive_dacl = "D:P(A;;FA;;;WD)\0".encode(Encoding::UTF_16LE).b
      expect(staging.convert_security_descriptor(permissive_dacl, 1, arguments.last, nil)).not_to eq(0)
      0
    end
    expect(Irasutoya::ResponseFetcher).not_to receive(:stream)

    expect { illustration.download_image(@destination) }.to raise_error(IOError, /expected private access control list/)
    expect(Dir.children(@directory)).to be_empty
  end

  {
    jpeg: %w[turbojpeg.dll libturbojpeg.dll],
    webp: %w[libwebp-7.dll libwebp.dll webp.dll]
  }.each do |format, names|
    it "downloads #{format} with the fallback when decoder filenames exist only in the working directory" do
      require 'irasutoya/windows_decoder_library'
      library = Irasutoya.const_get(:WindowsDecoderLibrary)
      image = File.binread("spec/files/images/pixel.#{format}")
      stub_download(image)

      Dir.mktmpdir do |trusted_directory|
        allow(library).to receive(:decoder_directory).and_return(trusted_directory)
        names.each do |name|
          File.binwrite(File.join(@directory, name), '')
          path = "#{File.join(trusted_directory, name).tr('/', '\\')}\0".encode(Encoding::UTF_16LE).b
          expect(library).to receive(:load_library).with(path, nil, 0x900).and_call_original
        end

        Dir.chdir(@directory) { expect(illustration.download_image(@destination)).to eq(image.bytesize) }
        expect(File.binread(@destination)).to eq(image)
      end
    end
  end

  def stub_download(body)
    allow(Irasutoya::ResponseFetcher).to receive(:stream).with(url, any_args) do |*, &write|
      write.call(body)
      yield if block_given?
      body.bytesize
    end
  end
end
