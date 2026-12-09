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

  it 'replaces an existing destination after validating the response' do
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

  def stub_download(body)
    allow(Irasutoya::ResponseFetcher).to receive(:stream).with(url, any_args) do |*, &write|
      write.call(body)
      yield if block_given?
      body.bytesize
    end
  end
end
