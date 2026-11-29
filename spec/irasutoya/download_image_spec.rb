# frozen_string_literal: true

require 'socket'
require 'tempfile'
require 'timeout'

RSpec.describe 'Irasutoya::Irasuto#download_image' do # rubocop:disable Metrics/BlockLength
  let(:illustration) do
    Irasutoya::Irasuto.new(
      url: 'https://www.irasutoya.com/2014/03/blog-post.html',
      title: 'Title',
      description: 'Description',
      image_urls: image_urls
    )
  end

  it 'writes the fetched image bytes to the given path' do
    body = "\xFF\xD8\xFF".b
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      Tempfile.create('irasuto-image') do |file|
        expect(illustration.download_image(file.path)).to eq(body.bytesize)
        expect(File.binread(file.path)).to eq(body)
      end
    end
  end

  { '204 No Content' => 'Content-Type: image/png', '200 OK' => 'Content-Length: 0' }.each do |status, headers|
    it "raises IOError and preserves the destination when #{status} has an empty body" do
      with_response(headers, '', status: status) do |url|
        self.image_urls = [url]
        Tempfile.create('irasuto-image') do |file|
          original = 'existing image'.b
          File.binwrite(file.path, original)

          expect { illustration.download_image(file.path) }.to raise_error(IOError, 'Image response body is empty')
          expect(File.binread(file.path)).to eq(original)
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

  it 'raises Irasutoya::ResponseTooLargeError and leaves the file untouched when the image exceeds the byte cap' do
    body = 'a lot of image bytes'.b
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      self.image_urls = [url]
      stub_const('Irasutoya::Irasuto::MAX_IMAGE_BYTES', body.bytesize - 1)
      Tempfile.create('irasuto-image') do |file|
        expect { illustration.download_image(file.path) }.to raise_error(Irasutoya::ResponseTooLargeError)
        expect(File.binread(file.path)).to eq('')
      end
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

  %w[127.0.0.1 10.0.0.1 172.31.0.1 192.168.0.1 169.254.169.254 0.0.0.0
     [::1] [fe80::1] [fd00::1] [::ffff:127.0.0.1]].each do |host|
    it "rejects #{host} before creating an HTTP session" do
      self.image_urls = ["http://#{host}/image.png"]
      expect(Net::HTTP).not_to receive(:new)
      expect_blocked_download
    end
  end

  it 'rejects a hostname with both public and private DNS answers' do
    self.image_urls = ['http://images.example/image.png']
    expect(Addrinfo).to receive(:getaddrinfo)
      .with('images.example', 80, nil, :STREAM)
      .and_return([Addrinfo.tcp('8.8.8.8', 80), Addrinfo.tcp('192.168.1.2', 80)])
    expect(Net::HTTP).not_to receive(:new)
    expect_blocked_download
  end

  it 'rejects a redirect to a private address before connecting to it' do
    allow(Addrinfo).to receive(:getaddrinfo).with('127.0.0.1', 1, nil, :STREAM).and_call_original
    with_response('Location: http://127.0.0.1:1/internal', '', status: '302 Found') do |url|
      self.image_urls = [url]
      allow(Net::HTTP).to receive(:new).and_call_original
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

  def expect_blocked_download
    Tempfile.create('irasuto-image') do |file|
      File.binwrite(file.path, 'original')
      expect { illustration.download_image(file.path) }.to raise_error(ArgumentError, /public IP addresses/)
      expect(File.binread(file.path)).to eq('original')
    end
  end

  def stub_public_connection(host, port, ip)
    expect(Addrinfo).to receive(:getaddrinfo)
      .with(host, port, nil, :STREAM)
      .and_return([Addrinfo.tcp(ip, port)])
    expect(TCPSocket).to receive(:open).with(ip, port, any_args).and_wrap_original do |open, _, *args, **kwargs|
      open.call('127.0.0.1', *args, **kwargs)
    end
  end

  def with_response(headers, body, status: '200 OK', host: 'images.example', ip: '8.8.8.8')
    TCPServer.open('127.0.0.1', 0) do |server|
      port = server.addr[1]
      stub_public_connection(host, port, ip)
      worker = Thread.new do
        socket = server.accept
        socket.gets("\r\n\r\n")
        socket.write("HTTP/1.1 #{status}\r\nConnection: close\r\n#{headers}\r\n\r\n", body)
        socket.read
      ensure
        socket&.close
      end
      Timeout.timeout(5) do
        yield "http://#{host}:#{port}/"
        expect(worker.value).to eq('')
      end
    ensure
      worker&.kill
      worker&.join
    end
  end
end
