# frozen_string_literal: true

require 'io/wait'
require 'socket'
require 'tempfile'
require 'tmpdir'

RSpec.describe 'Illustration fetch deadlines' do
  let(:server) { TCPServer.new('127.0.0.1', 0) }
  let(:trusted_url) { 'https://www.irasutoya.com' }

  before do
    stub_const('Irasutoya::Modules::HasDocumentFetcher::FETCH_TIMEOUT', 0.5)
    allow(Timeout).to receive(:timeout).and_call_original
    allow(Net::HTTP).to receive(:new).and_call_original
    allow(Net::HTTP).to receive(:new).with('www.irasutoya.com', 443, any_args).and_wrap_original do |new_http, *|
      http = new_http.call('127.0.0.1', server.addr[1], nil)
      allow(http).to receive(:use_ssl=).with(true)
      http
    end
  end

  after do
    @worker&.kill
    @worker&.join
    server.close
  end

  it 'closes an interrupted download and reconnects for the next fetch' do
    stream = lambda do |socket|
      socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n")
      loop do
        socket.write("1\r\na\r\n")
        break socket.read(1) if socket.wait_readable(0.05)
      end
    rescue Errno::ECONNRESET, Errno::EPIPE
      nil
    end
    serve(stream, response('200 OK', body: File.read('spec/files/show.html'), delay: 0))

    expect_timeout { fetch_illustration('/detail') }
    expect(fetch_illustration('/next').title).to eq('太った少年のイラスト（肥満）')
    expect(@worker.join(1)).to be(@worker)
    expect(@requests.pop(true)).to start_with('GET /detail ')
    expect(@requests.pop(true)).to start_with('GET /next ')
  end

  it 'closes an oversized page and reconnects for the next fetch' do
    html = File.read('spec/files/show.html')
    stub_const('Irasutoya::Modules::HasDocumentFetcher::MAX_HTML_BYTES', html.bytesize)
    stream = lambda do |socket|
      socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n", "#{(html.bytesize + 1).to_s(16)}\r\n",
                   html, '!')
      socket.read
    end
    serve(stream, response('200 OK', body: html, delay: 0))

    expect { fetch_illustration('/oversized') }.to raise_error(Irasutoya::ResponseTooLargeError)
    expect(fetch_illustration('/next').title).to eq('太った少年のイラスト（肥満）')
    expect(@worker.join(1)).to be(@worker)
  end

  [Errno::ENOSPC, IOError, Errno::EPIPE].each do |error_class|
    it "preserves #{error_class} without retrying when the chunk terminator never arrives" do
      stub_image_connection
      stalled = lambda do |socket|
        socket.write("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n4\r\ndata")
        expect(socket.read).to eq('')
      end
      image = File.binread('spec/files/images/pixel.png')
      serve(stalled, response('200 OK', body: image, delay: 0))
      illustration = Irasutoya::Irasuto.new(
        url: trusted_url, title: '', description: '',
        image_urls: ["#{trusted_url}/broken.png", "#{trusted_url}/next.png"]
      )
      write_error = error_class.new
      staging = Irasutoya.const_get(:ImageStaging)
      allow(staging).to receive(:publish).and_wrap_original do |publish, destination, &download|
        publish.call(destination) do |file|
          allow(file).to receive(:write).and_raise(write_error)
          download.call(file)
        end
      end

      Dir.mktmpdir do |dir|
        path = File.join(dir, 'image.png')
        File.binwrite(path, 'existing image')
        expect { illustration.download_image(path) }.to raise_error(error_class) do |error|
          expect(error).to equal(write_error)
        end
        expect(File.binread(path)).to eq('existing image')
        expect(Dir.children(dir)).to eq(['image.png'])

        allow(staging).to receive(:publish).and_call_original
        expect(illustration.download_image(path, index: 1)).to eq(image.bytesize)
        expect(File.binread(path)).to eq(image)
      end
      expect(@worker.join(1)).to be(@worker)
      expect(@requests.pop(true)).to start_with('GET /broken.png ')
      expect(@requests.pop(true)).to start_with('GET /next.png ')
      expect(@requests).to be_empty
    end
  end

  { 'gzip' => Zlib.method(:gzip), 'deflate' => Zlib.method(:deflate) }.each do |encoding, compressor|
    it "preserves a #{encoding} decoding error when the chunk terminator never arrives" do
      stub_image_connection

      malformed = lambda do |socket|
        socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: #{encoding}\r\nTransfer-Encoding: chunked\r\n\r\n4\r\noops")
        expect(socket.read).to eq('')
      end
      image = File.binread('spec/files/images/pixel.png')
      valid = lambda do |socket|
        compressed = compressor.call(image)
        socket.write("HTTP/1.1 200 OK\r\nContent-Encoding: #{encoding}\r\nTransfer-Encoding: chunked\r\n\r\n",
                     "#{compressed.bytesize.to_s(16)}\r\n", compressed, "\r\n0\r\n\r\n")
      end
      serve(malformed, valid)
      illustration = Irasutoya::Irasuto.new(
        url: trusted_url, title: '', description: '',
        image_urls: ["#{trusted_url}/broken.png", "#{trusted_url}/next.png"]
      )

      Tempfile.create('irasuto-image') do |file|
        expect do
          begin
            illustration.download_image(file.path)
          rescue Zlib::DataError
            expect(File.binread(file.path)).to be_empty
            illustration.download_image(file.path, index: 1)
            raise
          end
        end.to raise_error(Zlib::DataError)
        expect(File.binread(file.path)).to eq(image)
      end
      expect(@worker.join(1)).to be(@worker)
      expect(@requests.pop(true)).to start_with('GET /broken.png ')
      expect(@requests.pop(true)).to start_with('GET /next.png ')
    end
  end

  it 'shares the deadline across redirects' do
    serve(
      response('302 Found', location: '/detail', delay: 0.35),
      response('200 OK', body: File.read('spec/files/show.html'), delay: 0.35)
    )

    expect_timeout { fetch_illustration('/redirect') }
    expect(Timeout).to have_received(:timeout).with(0.5, Irasutoya.const_get(:FetchDeadlineExceeded)).once
    expect(@requests.pop(true)).to start_with('GET /redirect ')
    expect(@requests.pop(true)).to start_with('GET /detail ')
  end

  it 'passes the original monotonic deadline to nested fetches' do
    fetcher = Irasutoya::Modules::HasDocumentFetcher
    started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    fetcher.with_fetch_timeout do |deadline|
      expect(deadline).to be >= started_at + 0.5
      2.times do
        expect(fetcher.with_fetch_timeout { |nested_deadline| nested_deadline }).to eq(deadline)
      end
    end
    expect(Timeout).to have_received(:timeout).with(0.5, Irasutoya.const_get(:FetchDeadlineExceeded)).once
  end

  it 'enforces a deadline when the document fetcher is called directly' do
    serve(response('200 OK', body: '<html></html>', delay: 1))

    expect_timeout { Irasutoya::Irasuto.fetch_page_and_parse("#{trusted_url}/detail") }
    expect(Timeout).to have_received(:timeout).with(0.5, Irasutoya.const_get(:FetchDeadlineExceeded)).once
    expect(@requests.pop(true)).to start_with('GET /detail ')
  end

  it 'follows an explicitly empty gzip-labeled redirect and parses the destination' do
    serve(
      response('302 Found', location: '/detail', encoding: 'gzip', delay: 0),
      response('200 OK', body: File.read('spec/files/show.html'), delay: 0)
    )

    expect(fetch_illustration('/redirect').title).to eq('太った少年のイラスト（肥満）')
    expect(@requests.pop(true)).to start_with('GET /redirect ')
    expect(@requests.pop(true)).to start_with('GET /detail ')
  end

  it 'raises a decoding error for an invalid gzip body on a successful page response' do
    serve(response('200 OK', body: 'invalid gzip', encoding: 'gzip', delay: 0))

    expect { fetch_illustration('/detail') }.to raise_error(Zlib::DataError)
  end

  it 'shares the deadline across search pages' do
    first_page = '<a class="blog-pager-older-link" href="/search?q=cat&amp;start=7">Next</a>'
    serve(
      response('302 Found', location: '/listing', delay: 0),
      response('200 OK', body: first_page, delay: 0.35),
      response('200 OK', body: '<html></html>', delay: 0.35)
    )

    expect_timeout { Irasutoya::Irasuto.search(query: 'cat', page: 1) }
    expect(Timeout).to have_received(:timeout).with(0.5, Irasutoya.const_get(:FetchDeadlineExceeded)).once
    expect(@requests.pop(true)).to start_with('GET /search?q=cat ')
    expect(@requests.pop(true)).to start_with('GET /listing ')
    expect(@requests.pop(true)).to start_with('GET /search?q=cat&start=7 ')
  end

  it 'shares the deadline across both random feed requests and the detail request' do
    feed = JSON.generate(feed: {
                           'openSearch$totalResults' => { '$t' => '2' },
                           'entry' => [{ link: [{ rel: 'alternate', href: "#{trusted_url}/detail" }] }]
                         })
    serve(
      response('200 OK', body: "callback(#{feed});", delay: 0.15),
      response('200 OK', body: "callback(#{feed});", delay: 0.15),
      response('302 Found', location: '/redirected-detail', delay: 0),
      response('200 OK', body: File.read('spec/files/show.html'), delay: 0.35)
    )
    allow(Random).to receive(:rand).with(2).and_return(1)

    expect_timeout { Irasutoya::Irasuto.random }
    expect(Timeout).to have_received(:timeout).with(0.5, Irasutoya.const_get(:FetchDeadlineExceeded)).once
    expect(@requests.pop(true)).to start_with('GET /feeds/posts/summary?start-index=1&')
    expect(@requests.pop(true)).to start_with('GET /feeds/posts/summary?start-index=2&')
    expect(@requests.pop(true)).to start_with('GET /detail ')
    expect(@requests.pop(true)).to start_with('GET /redirected-detail ')
  end

  it 'shares the original deadline across a missing random post and its replacement' do
    serve(
      response('200 OK', body: random_feed('/deleted'), delay: 0.1),
      response('404 Not Found', delay: 0.14),
      response('200 OK', body: random_feed('/replacement'), delay: 0.08),
      response('200 OK', body: File.read('spec/files/show.html'), delay: 0.32)
    )

    expect_timeout { Irasutoya::Irasuto.random }
    expect(@requests.pop(true)).to start_with('GET /feeds/posts/summary?start-index=1&')
    expect(@requests.pop(true)).to start_with('GET /deleted ')
    expect(@requests.pop(true)).to start_with('GET /feeds/posts/summary?start-index=1&')
    expect(@requests.pop(true)).to start_with('GET /replacement ')
  end

  def random_feed(path)
    feed = {
      'openSearch$totalResults' => { '$t' => '1' },
      'entry' => [{ link: [{ rel: 'alternate', href: "#{trusted_url}#{path}" }] }]
    }
    "callback(#{JSON.generate(feed: feed)});"
  end

  def fetch_illustration(path)
    Irasutoya::IrasutoLink.new(title: '', show_url: "#{trusted_url}#{path}").fetch_irasuto
  end

  def stub_image_connection
    public_ip = '8.8.8.8'
    allow(Addrinfo).to receive(:getaddrinfo)
      .with('www.irasutoya.com', 443, nil, :STREAM)
      .and_return([Addrinfo.tcp(public_ip, 443)])
    allow(TCPSocket).to receive(:open).and_call_original
    allow(TCPSocket).to receive(:open)
      .with(public_ip, server.addr[1], any_args).and_wrap_original do |open, _, *args, **kwargs|
      open.call('127.0.0.1', *args, **kwargs)
    end
  end

  def expect_timeout(&block)
    expect do
      Timeout.timeout(3, RuntimeError, 'Fetch exceeded the test time limit', &block)
    end.to raise_error(Timeout::Error)
  end

  def serve(*responses)
    listener = server
    @requests = Queue.new
    @worker = Thread.new do
      responses.map do |respond|
        socket = listener.accept
        begin
          @requests << socket.gets
          socket.each_line { |line| break if line == "\r\n" }
          respond.call(socket)
        ensure
          socket.close
        end
      end.last
    end
  end

  def response(status, body: '', location: nil, encoding: nil, delay:)
    lambda do |socket|
      sleep delay
      headers = ["HTTP/1.1 #{status}", 'Connection: close', "Content-Length: #{body.bytesize}"]
      headers << "Location: #{location}" if location
      headers << "Content-Encoding: #{encoding}" if encoding
      socket.write(headers.join("\r\n") + "\r\n\r\n" + body)
    end
  end
end
