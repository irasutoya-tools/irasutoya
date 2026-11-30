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

  before { allow(Net::HTTP).to receive(:new).and_call_original }

  it 'rejects an HTTP image URL before resolving its host and preserves the existing destination' do
    self.image_urls = ['http://images.example/image.png']
    expect(Addrinfo).not_to receive(:getaddrinfo)
    expect(Net::HTTP).not_to receive(:new)
    expect_blocked_download('Expected an HTTPS image URL')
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

  it 'preserves the destination when the deadline expires waiting for another origin to release a session' do
    pool = Irasutoya.const_get(:HttpSessionPool).new(max_total_connections: 1)
    stub_const('Irasutoya::HTTP_TRANSPORT', pool)
    stub_const('Irasutoya::Modules::HasDocumentFetcher::FETCH_TIMEOUT', 0.2)
    self.image_urls = ['https://images.example/image.png']
    allow(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp('8.8.8.8', 443)])
    expect(Net::HTTP).not_to receive(:new)
    held_origin = [Process.pid, 'https', 'example.com', 443, nil, nil]

    with_destination do |path, dir|
      pool.send(:with_session, held_origin) do
        expect { illustration.download_image(path) }.to raise_error(Timeout::Error)
      end
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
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

  it 'follows a redirect to a public CDN using its separately validated IP' do
    allow(TCPServer).to receive(:open).and_call_original
    with_response('Content-Length: 3', 'img', host: 'cdn.example', ip: '2001:4860::1') do |cdn_url|
      with_response("Location: #{cdn_url}", '', status: '302 Found') do |url|
        self.image_urls = [url]
        Tempfile.create('irasuto-image') do |file|
          illustration.download_image(file.path)
          expect(File.binread(file.path)).to eq('img')
        end
      end
    end
  end

  it 'rejects a redirect to HTTP before resolving or connecting to its target' do
    expect(Addrinfo).not_to receive(:getaddrinfo).with('cdn.example', any_args)
    expect(Net::HTTP).not_to receive(:new).with('cdn.example', any_args)
    with_response('Location: http://cdn.example/image.png', '', status: '302 Found') do |url|
      self.image_urls = [url]
      expect_blocked_download('HTTP redirect to unsupported scheme: http', IOError)
    end
  end

  it 'tries the next validated public IP when the first connection is refused' do
    with_response('Content-Length: 3', 'img', unreachable_ip: '2001:4860::1') do |url|
      self.image_urls = [url]
      with_destination do |path, _dir|
        expect(illustration.download_image(path)).to eq(3)
        expect(File.binread(path)).to eq('img')
      end
    end
  end

  it 'propagates the last connection error when all validated public IPs fail' do
    self.image_urls = ['https://images.example/image.png']
    stub_tls_connection('images.example', 443)
    expect(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp('2001:4860::1', 443), Addrinfo.tcp('8.8.8.8', 443)])
    expect(TCPSocket).to receive(:open).with('2001:4860::1', 443, any_args).ordered.and_raise(Errno::ENETUNREACH)
    expect(TCPSocket).to receive(:open).with('8.8.8.8', 443, any_args).ordered.and_raise(Errno::ECONNREFUSED)
    with_destination do |path, dir|
      expect { illustration.download_image(path) }.to raise_error(Errno::ECONNREFUSED)
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  %w[127.0.0.1 10.0.0.1 172.31.0.1 192.168.0.1 169.254.169.254 0.0.0.0
     [::1] [fe80::1] [fd00::1] [::ffff:127.0.0.1]].each do |host|
    it "rejects #{host} before creating an HTTP session" do
      self.image_urls = ["https://#{host}/image.png"]
      expect(Net::HTTP).not_to receive(:new)
      expect_blocked_download
    end
  end

  it 'rejects a hostname with both public and private DNS answers' do
    self.image_urls = ['https://images.example/image.png']
    expect(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp('8.8.8.8', 443), Addrinfo.tcp('192.168.1.2', 443)])
    expect(Net::HTTP).not_to receive(:new)
    expect_blocked_download
  end

  it 'rejects a redirect to a private address before connecting to it' do
    allow(Addrinfo).to receive(:getaddrinfo).with('127.0.0.1', 1, nil, :STREAM).and_call_original
    with_response('Location: https://127.0.0.1:1/internal', '', status: '302 Found') do |url|
      self.image_urls = [url]
      expect(Net::HTTP).not_to receive(:new).with('127.0.0.1', any_args)
      expect_blocked_download
    end
  end

  it 'resolves a redirect hostname again and rejects a private DNS answer' do
    with_response('Location: /other.png', '', status: '302 Found') do |url|
      self.image_urls = [url]
      port = URI.parse(url).port
      expect(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', port, nil, :STREAM)
        .and_return([Addrinfo.tcp('169.254.1.2', port)])
      expect_blocked_download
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

  def expect_blocked_download(message = /public IP addresses/, error = ArgumentError)
    with_destination do |path, dir|
      expect { illustration.download_image(path) }.to raise_error(error, message)
      expect(File.binread(path)).to eq('existing image')
      expect(Dir.children(dir)).to eq(['image.png'])
    end
  end

  def stub_tls_connection(host, port)
    allow(Net::HTTP).to receive(:new).with(host, port, any_args).and_wrap_original do |new_http, *args|
      new_http.call(*args).tap { |http| expect(http).to receive(:use_ssl=).with(true) }
    end
  end

  def stub_public_connection(host, port, ip, unreachable_ip)
    if unreachable_ip
      expect(TCPSocket).to receive(:open).with(unreachable_ip, port, any_args).ordered.and_raise(Errno::ECONNREFUSED)
    end
    expect(Addrinfo).to receive(:getaddrinfo)
      .with(host, port, nil, :STREAM)
      .and_return([unreachable_ip, ip].compact.map { |address| Addrinfo.tcp(address, port) })
    connection = expect(TCPSocket).to receive(:open).with(ip, port, any_args)
    connection.ordered if unreachable_ip
    connection.and_wrap_original do |open, _, *args, **kwargs|
      open.call('127.0.0.1', *args, **kwargs)
    end
  end

  def with_response(headers, body, close_after_write: false, after_write: nil, status: '200 OK',
                    host: 'images.example', ip: '8.8.8.8', unreachable_ip: nil)
    TCPServer.open('127.0.0.1', 0) do |server|
      port = server.addr[1]
      stub_tls_connection(host, port)
      stub_public_connection(host, port, ip, unreachable_ip)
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
        yield "https://#{host}:#{port}/"
        expect(worker.value).to eq(close_after_write ? nil : '')
      end
    ensure
      worker&.kill
      worker&.join
    end
  end
end
