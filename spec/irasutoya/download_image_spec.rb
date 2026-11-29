# frozen_string_literal: true

require 'socket'
require 'tempfile'
require 'timeout'
require 'tmpdir'
require 'zlib'

RSpec.describe 'Irasutoya::Irasuto#download_image' do # rubocop:disable Metrics/BlockLength
  let(:illustration) do
    Irasutoya::Irasuto.new(
      url: 'https://www.irasutoya.com/2014/03/blog-post.html',
      title: 'Title',
      description: 'Description',
      image_urls: image_urls
    )
  end

  it 'writes a complete response and returns the number of bytes written' do
    body = "\xFF\xD8\xFF".b
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      Tempfile.create('irasuto-image') do |file|
        expect(illustration.download_image(file.path)).to eq(body.bytesize)
        expect(File.binread(file.path)).to eq(body)
      end
    end
  end

  it 'rejects partial content and preserves the existing destination' do
    headers = "Content-Length: 3\r\nContent-Range: bytes 0-2/100"
    with_response(headers, 'abc', status: '206 Partial Content') do |url|
      self.image_urls = [url]
      with_destination do |path, dir|
        expect { illustration.download_image(path) }.to raise_error(Net::HTTPError, '206 Partial Content')
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  { '204 No Content' => 'Content-Type: image/png', '200 OK' => 'Content-Length: 0' }.each do |status, headers|
    it "raises IOError and preserves the destination when #{status} has an empty body" do
      with_response(headers, '', status: status) do |url|
        self.image_urls = [url]
        with_destination do |path, dir|
          expect { illustration.download_image(path) }.to raise_error(IOError, 'Image response body is empty')
          expect(File.binread(path)).to eq('existing image')
          expect(Dir.children(dir)).to eq(['image.png'])
        end
      end
    end
  end

  it 'downloads the image at the given index' do
    second = 'second-image'.b
    with_response("Content-Length: #{second.bytesize}", second) do |second_url|
      self.image_urls = ['http://unused.invalid/first.png', second_url]
      Tempfile.create('irasuto-image') do |file|
        illustration.download_image(file.path, index: 1)

        expect(File.binread(file.path)).to eq(second)
      end
    end
  end

  it 'preserves the access permissions of an existing image when replacing it' do
    body = 'replacement image'.b
    with_destination do |path, _dir|
      File.chmod(0o640, path)
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(body.bytesize)
        expect(File.binread(path)).to eq(body)
        expect(File.stat(path).mode & 0o777).to eq(0o640)
      end
    end
  end

  it 'applies the process umask when creating a new image' do
    previous_umask = File.umask(0o027)
    with_destination do |path, dir|
      File.unlink(path)
      with_response('Content-Length: 5', 'image') do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(5)
        expect(File.stat(path).mode & 0o777).to eq(0o640)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  ensure
    File.umask(previous_umask)
  end

  it 'preserves an existing image when the destination cannot be opened for writing' do
    with_destination do |path, dir|
      File.chmod(0o444, path)
      skip 'Process can write to read-only files' if File.writable?(path)

      with_response('Content-Length: 5', 'image') do |url|
        self.image_urls = [url]
        expect { illustration.download_image(path) }.to raise_error(Errno::EACCES)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'updates the target of a relative symbolic link while preserving the link' do
    body = 'replacement image'.b
    with_destination do |path, dir|
      link = File.join(dir, 'linked.png')
      File.symlink(File.basename(path), link)
      File.chmod(0o640, path)
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(link)).to eq(body.bytesize)
        expect(File.readlink(link)).to eq(File.basename(path))
        expect(File.binread(path)).to eq(body)
        expect(File.stat(path).mode & 0o777).to eq(0o640)
      end
    end
  end

  it 'creates the missing target of a dangling symbolic link' do
    body = 'new image'.b
    with_destination do |path, dir|
      File.unlink(path)
      link = File.join(dir, 'linked.png')
      File.symlink(path, link)
      with_response("Content-Length: #{body.bytesize}", body) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(link)).to eq(body.bytesize)
        expect(File.readlink(link)).to eq(path)
        expect(File.binread(path)).to eq(body)
      end
    end
  end

  it 'writes a near-limit gzip image incrementally and replaces the destination when complete' do
    half = ('a' * ((Irasutoya::Irasuto::MAX_IMAGE_BYTES - 2) / 2)).b
    first = Zlib.gzip(half)
    last = Zlib.gzip(half)
    with_destination do |path, dir|
      between_members = lambda do |socket|
        temp_path = Dir.glob(File.join(dir, '.irasuto-image-*')).first
        sleep(0.001) until temp_path && File.size(temp_path).positive?
        expect(File.binread(path)).to eq('existing image')
        socket.write(last)
      end
      with_response(gzip_headers(first.bytesize + last.bytesize), first, after_write: between_members) do |url|
        self.image_urls = [url]
        expect(illustration.download_image(path)).to eq(half.bytesize * 2)
        expect(File.binread(path)).to eq(half * 2)
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  it 'preserves the destination and removes the temporary file when the decoded byte cap is exceeded' do
    compressed = Zlib.gzip('a' * 65_536)
    stub_const('Irasutoya::Irasuto::MAX_IMAGE_BYTES', 32_768)

    expect_failed_download(gzip_headers(compressed.bytesize), compressed, Irasutoya::ResponseTooLargeError)
  end

  it 'preserves the destination and removes the temporary file when chunked gzip decoding fails' do
    headers = "Content-Encoding: gzip\r\nTransfer-Encoding: chunked"
    expect_failed_download(headers, "4\r\noops", Zlib::DataError)
  end

  it 'preserves the destination and removes the temporary file when the transfer is truncated' do
    expect_failed_download('Content-Length: 65000', 'a' * 32_768, EOFError, close_after_write: true)
  end

  it 'preserves the destination and removes the temporary file when the fetch deadline expires' do
    stub_const('Irasutoya::Modules::HasDocumentFetcher::FETCH_TIMEOUT', 0.2)
    expect_failed_download('Transfer-Encoding: chunked', "8000\r\n#{'a' * 32_768}", Timeout::Error)
  end

  it 'raises ArgumentError for an out-of-range index without making a request' do
    self.image_urls = ['http://127.0.0.1:1/unused']

    Tempfile.create('irasuto-image') do |file|
      expect { illustration.download_image(file.path, index: 1) }
        .to raise_error(ArgumentError, 'No image at index 1')
      expect(File.exist?(file.path)).to be(true)
      expect(File.binread(file.path)).to eq('')
    end
  end

  {
    'a self-redirect' => { '/a' => '/a' },
    'a fragment-only redirect' => { '/a' => '#preview' },
    'a two-URL cycle' => { '/a' => '/b', '/b' => '/a' }
  }.each do |description, locations|
    it "stops #{description} before repeating an image request" do
      self.image_urls = ['https://example.com/a']
      paths = []
      allow(Irasutoya.const_get(:HTTP_TRANSPORT)).to receive(:request) do |uri, &request|
        paths << uri.request_uri
        response = Net::HTTPFound.new('1.1', '302', 'Found')
        response['Location'] = locations.fetch(uri.request_uri)
        request.call(nil, response)
      end

      Tempfile.create('irasuto-image') do |file|
        expect { illustration.download_image(file.path) }.to raise_error(IOError, 'HTTP redirect cycle detected')
        expect(paths).to eq(locations.keys)
      end
    end
  end

  attr_accessor :image_urls

  def gzip_headers(length)
    "Content-Encoding: gzip\r\nContent-Length: #{length}"
  end

  def with_destination
    Dir.mktmpdir('irasuto-download') do |dir|
      path = File.join(dir, 'image.png')
      File.binwrite(path, 'existing image')
      yield path, dir
    end
  end

  def expect_failed_download(headers, body, error, **options)
    with_destination do |path, dir|
      with_response(headers, body, **options) do |url|
        self.image_urls = [url]
        expect { illustration.download_image(path) }.to raise_error(error)
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])
      end
    end
  end

  def with_response(headers, body, close_after_write: false, after_write: nil, status: '200 OK')
    TCPServer.open('127.0.0.1', 0) do |server|
      worker = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        socket.write("HTTP/1.1 #{status}\r\nConnection: close\r\n#{headers}\r\n\r\n", body)
        after_write&.call(socket)
        socket.read unless close_after_write
      ensure
        socket&.close
      end
      Timeout.timeout(5) do
        yield "http://127.0.0.1:#{server.addr[1]}/"
        expect(worker.value).to eq(close_after_write ? nil : '')
      end
    ensure
      worker&.kill
      worker&.join
    end
  end
end
