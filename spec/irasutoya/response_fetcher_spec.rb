# frozen_string_literal: true

require 'socket'
require 'timeout'
require 'zlib'

RSpec.describe Irasutoya::ResponseFetcher do
  it 'rejects a non-HTTP URL without making a request' do
    expect { described_class.get('ftp://example.com/file', max_bytes: 10) }
      .to raise_error(ArgumentError, 'Expected an HTTP or HTTPS URL')
  end

  it 'returns the final body and content type after a redirect' do
    with_response("Content-Length: 2\r\nContent-Type: text/plain", 'ok') do |target|
      with_response("Location: #{target}\r\nContent-Length: 0", '', status: '302 Found') do |url|
        expect(described_class.get(url, max_bytes: 2)).to eq(['ok', 'text/plain'])
      end
    end
  end

  it 'rejects a redirect to an unsupported scheme' do
    headers = "Location: ftp://example.com/file\r\nContent-Length: 0"
    with_response(headers, '', status: '302 Found') do |url|
      expect { described_class.get(url, max_bytes: 10) }
        .to raise_error(IOError, 'HTTP redirect to unsupported scheme: ftp')
    end
  end

  it 'rejects a response that ends before its declared length' do
    with_response('Content-Length: 100', 'partial', close_after_write: true) do |url|
      expect { described_class.get(url, max_bytes: 100) }.to raise_error(EOFError)
    end
  end

  it 'accepts a multibyte response at the byte limit' do
    body = '日本語'
    with_response("Content-Length: #{body.bytesize}", body) do |url|
      expect(described_class.get(url, max_bytes: body.bytesize)).to eq([body.b, nil])
    end
  end

  it 'closes an oversized chunked response before the server finishes sending it' do
    with_response('Transfer-Encoding: chunked', "4\r\nabcd\r\n4\r\nefgh\r\n") do |url|
      expect { described_class.get(url, max_bytes: 7) }
        .to raise_error(Irasutoya::ResponseTooLargeError, 'HTTP response exceeds the 7-byte limit')
    end
  end

  it 'closes an oversized chunked response before receiving the chunk terminator' do
    with_response('Transfer-Encoding: chunked', "4\r\nabcd\r\n4\r\nefgh") do |url|
      expect { described_class.get(url, max_bytes: 7) }
        .to raise_error(Irasutoya::ResponseTooLargeError, 'HTTP response exceeds the 7-byte limit')
    end
  end

  it 'preserves the Net::HTTP line error when a chunk extension fits the overall framing budget' do
    stub_const('Net::HTTPResponse::MAX_RESPONSE_HEADER_LENGTH', 128)
    body = "1;name=#{'a' * 128}\r\nx\r\n0\r\n\r\n"

    with_response('Transfer-Encoding: chunked', body) do |url|
      expect { described_class.get(url, max_bytes: 1) }
        .to raise_error(Net::HTTPBadResponse, 'response line too long')
    end
  end

  it 'closes a response whose chunk extensions cumulatively exceed the framing limit' do
    stub_const('Irasutoya::ChunkedReadGuard::MAX_FRAMING_BYTES', 64)
    chunk = "1;name=#{'a' * 30}\r\nx\r\n"

    with_response('Transfer-Encoding: chunked', chunk * 2) do |url|
      expect { described_class.get(url, max_bytes: 2) }
        .to raise_error(Irasutoya::ResponseTooLargeError, /chunk framing/)
    end
  end

  it 'accepts extensions and trailers at the framing limit with a payload at its own limit' do
    body = "2;name=value\r\nok\r\n0\r\nX-Trailer: value\r\n\r\n"
    stub_const('Irasutoya::ChunkedReadGuard::MAX_FRAMING_BYTES', body.bytesize - 2)

    with_response('Transfer-Encoding: chunked', body) do |url|
      expect(described_class.get(url, max_bytes: 2)).to eq(['ok', nil])
    end
  end

  it 'counts chunk terminators in the same framing budget as extensions and trailers' do
    body = "2;name=value\r\nok\r\n0\r\nX-Trailer: value\r\n\r\n"
    stub_const('Irasutoya::ChunkedReadGuard::MAX_FRAMING_BYTES', body.bytesize - 3)

    with_response('Transfer-Encoding: chunked', body) do |url|
      expect { described_class.get(url, max_bytes: 2) }
        .to raise_error(Irasutoya::ResponseTooLargeError, /chunk framing/)
    end
  end

  it 'enforces the limit on decompressed bytes' do
    compressed = Zlib.gzip('a' * 1024)
    headers = "Content-Encoding: gzip\r\nContent-Length: #{compressed.bytesize}"
    with_response(headers, compressed) do |url|
      expect { described_class.get(url, max_bytes: 128) }
        .to raise_error(Irasutoya::ResponseTooLargeError, 'HTTP response exceeds the 128-byte limit')
    end
  end

  { 'gzip' => Zlib.method(:gzip), 'deflate' => Zlib.method(:deflate) }.each do |encoding, compressor|
    context "with #{encoding} and Content-Range" do
      let(:body) { 'a' * 1024 }
      let(:compressed) { compressor.call(body) }
      let(:headers) do
        size = compressed.bytesize
        "Content-Encoding: #{encoding}\r\nContent-Length: #{size}\r\nContent-Range: bytes 0-#{size - 1}/#{size}"
      end

      ['200 OK', '203 Non-Authoritative Information'].each do |status|
        context "with HTTP #{status}" do
          it 'decodes a response at the decoded byte limit' do
            with_response(headers, compressed, status: status) do |url|
              expect(described_class.get(url, max_bytes: body.bytesize)).to eq([body, nil])
            end
          end

          it 'rejects a response over the decoded byte limit' do
            with_response(headers, compressed, status: status) do |url|
              expect { described_class.get(url, max_bytes: body.bytesize - 1) }
                .to raise_error(Irasutoya::ResponseTooLargeError)
            end
          end

          context 'when the compressed body is larger than the decoded body' do
            let(:body) { 'ok' }

            it 'rejects a response over the encoded byte limit' do
              with_response(headers, compressed, status: status) do |url|
                expect { described_class.get(url, max_bytes: compressed.bytesize - 1) }
                  .to raise_error(Irasutoya::ResponseTooLargeError)
              end
            end
          end
        end
      end

      it 'rejects an unsolicited 206 response before decoding' do
        with_response(headers, compressed, status: '206 Partial Content') do |url|
          expect { described_class.get(url, max_bytes: 1) }.to raise_error(Net::HTTPError, '206 Partial Content')
        end
      end
    end
  end

  it 'rejects a fixed-length deflate response over the encoded limit when decoded bytes fit' do
    compressed = Zlib.deflate('ok')
    headers = "Content-Encoding: deflate\r\nContent-Length: #{compressed.bytesize}"
    with_response(headers, compressed) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize - 1) }
        .to raise_error(Irasutoya::ResponseTooLargeError)
    end
  end

  it 'closes an oversized chunked deflate response after inflation finishes and before the chunk terminator' do
    compressed = Zlib.deflate('ok')
    body = "#{compressed.bytesize.to_s(16)}\r\n#{compressed}\r\n1\r\nx"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize) }
        .to raise_error(Irasutoya::ResponseTooLargeError)
    end
  end

  it 'decodes a deflate stream split across chunks at the encoded byte limit' do
    compressed = Zlib.deflate('ok')
    first_chunk = compressed.byteslice(0...-1)
    last_chunk = compressed.byteslice(-1, 1)
    body = "#{first_chunk.bytesize.to_s(16)}\r\n#{first_chunk}\r\n1\r\n#{last_chunk}\r\n0\r\n\r\n"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect(described_class.get(url, max_bytes: compressed.bytesize)).to eq(['ok', nil])
    end
  end

  it 'rejects a second deflate stream in the same HTTP chunk' do
    compressed = Zlib.deflate('first') + Zlib.deflate('second')
    body = "#{compressed.bytesize.to_s(16)}\r\n#{compressed}\r\n0\r\n\r\n"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize) }.to raise_error(Zlib::DataError)
    end
  end

  it 'rejects trailing deflate bytes in a later HTTP chunk' do
    compressed = Zlib.deflate('first')
    body = "#{compressed.bytesize.to_s(16)}\r\n#{compressed}\r\n1\r\nx\r\n0\r\n\r\n"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize + 1) }.to raise_error(Zlib::DataError)
    end
  end

  it 'rejects an incomplete deflate stream in a complete fixed-length response' do
    compressed = Zlib.deflate('a' * 32_768).byteslice(0...-4)
    headers = "Content-Encoding: deflate\r\nContent-Length: #{compressed.bytesize}"
    with_response(headers, compressed) do |url|
      expect { described_class.get(url, max_bytes: 32_768) }.to raise_error(Zlib::BufError)
    end
  end

  it 'rejects an incomplete deflate stream in a complete chunked response' do
    compressed = Zlib.deflate('a' * 32_768).byteslice(0...-4)
    body = "#{compressed.bytesize.to_s(16)}\r\n#{compressed}\r\n0\r\n\r\n"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect { described_class.get(url, max_bytes: 32_768) }.to raise_error(Zlib::BufError)
    end
  end

  it 'enforces the decoded limit on deflate before receiving the chunk terminator' do
    compressed = Zlib.deflate('a' * 32_768)
    body = "#{compressed.bytesize.to_s(16)}\r\n#{compressed}"
    with_response("Content-Encoding: deflate\r\nTransfer-Encoding: chunked", body) do |url|
      expect { described_class.get(url, max_bytes: 128) }.to raise_error(Irasutoya::ResponseTooLargeError)
    end
  end

  it 'decodes a single gzip member at the byte limit' do
    compressed = Zlib.gzip('first')
    with_gzip_response(compressed) do |url|
      expect(described_class.get(url, max_bytes: compressed.bytesize)).to eq(['first', nil])
    end
  end

  it 'rejects a gzip response with zero encoded bytes' do
    with_gzip_response('') do |url|
      expect { described_class.get(url, max_bytes: 5) }.to raise_error(Zlib::BufError)
    end
  end

  it 'decodes a valid gzip member with an empty body' do
    compressed = Zlib.gzip('')
    with_gzip_response(compressed) do |url|
      expect(described_class.get(url, max_bytes: compressed.bytesize)).to eq(['', nil])
    end
  end

  it 'accepts a no-content response with a gzip header' do
    with_response('Content-Encoding: gzip', '', status: '204 No Content') do |url|
      expect(described_class.get(url, max_bytes: 5)).to eq(['', nil])
    end
  end

  it 'decodes concatenated gzip members at the encoded byte limit' do
    compressed = Zlib.gzip('first') + Zlib.gzip('second')
    with_gzip_response(compressed) do |url|
      expect(described_class.get(url, max_bytes: compressed.bytesize)).to eq(['firstsecond', nil])
    end
  end

  it 'enforces the decoded byte limit across gzip members' do
    member = Zlib.gzip('a' * 128)
    with_gzip_response(member * 2) do |url|
      expect { described_class.get(url, max_bytes: 128) }
        .to raise_error(Irasutoya::ResponseTooLargeError, 'HTTP response exceeds the 128-byte limit')
    end
  end

  it 'enforces the encoded byte limit when decoded bytes fit' do
    compressed = Zlib.gzip('first') + Zlib.gzip('')
    with_gzip_response(compressed) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize - 1) }
        .to raise_error(Irasutoya::ResponseTooLargeError)
    end
  end

  it 'closes an oversized chunked gzip response before receiving the chunk terminator' do
    member = Zlib.gzip('')
    chunk = "#{member.bytesize.to_s(16)}\r\n#{member}"
    with_response("Content-Encoding: gzip\r\nTransfer-Encoding: chunked", "#{chunk}\r\n#{chunk}") do |url|
      expect { described_class.get(url, max_bytes: member.bytesize) }
        .to raise_error(Irasutoya::ResponseTooLargeError)
    end
  end

  it 'rejects a truncated second gzip member' do
    compressed = Zlib.gzip('first') + Zlib.gzip('second').byteslice(0...-1)
    with_gzip_response(compressed) do |url|
      expect { described_class.get(url, max_bytes: compressed.bytesize) }.to raise_error(Zlib::BufError)
    end
  end

  it 'decodes gzip members split across HTTP chunks' do
    first_body = Random.new(0).bytes(256)
    first = Zlib.gzip(first_body)
    second = Zlib.gzip('second')
    chunks = [first.byteslice(0...-4), first.byteslice(-4..) + second.byteslice(0, 1), second.byteslice(1..)]
    body = chunks.map { |chunk| "#{chunk.bytesize.to_s(16)}\r\n#{chunk}\r\n" }.join
    with_response("Content-Encoding: x-gzip\r\nTransfer-Encoding: chunked", body + "0\r\n\r\n") do |url|
      expect(described_class.get(url, max_bytes: first.bytesize + second.bytesize)).to eq([first_body + 'second', nil])
    end
  end

  it 'rejects a redirect with no Location header' do
    with_response('Content-Length: 0', '', status: '302 Found') do |url|
      expect { described_class.get(url, max_bytes: 10) }
        .to raise_error(IOError, 'HTTP redirect (302) with missing or blank Location header')
    end
  end

  it 'rejects a redirect with a whitespace-only Location header' do
    with_response("Location:    \r\nContent-Length: 0", '', status: '302 Found') do |url|
      expect { described_class.get(url, max_bytes: 10) }
        .to raise_error(IOError, 'HTTP redirect (302) with missing or blank Location header')
    end
  end

  it 'reuses the connection after an explicitly empty gzip-labeled redirect' do
    with_keep_alive_redirect("Content-Length: 0\r\nContent-Encoding: gzip", reuse: true) do |url|
      expect(streamed_body(url)).to eq('ok')
    end
  end

  {
    'a positive Content-Length' => 'Content-Length: 9999999',
    'Transfer-Encoding alongside Content-Length: 0' => "Content-Length: 0\r\nTransfer-Encoding: chunked",
    'no explicit length' => ''
  }.each do |framing, headers|
    it "follows a redirect with #{framing} without waiting for its body" do
      with_keep_alive_redirect(headers, reuse: false) do |url|
        expect(streamed_body(url)).to eq('ok')
      end
    end
  end

  it 'limits a chain of distinct redirect URLs to sixty-five requests' do
    paths = []
    allow(Irasutoya.const_get(:HTTP_TRANSPORT)).to receive(:request) do |uri, &request|
      paths << uri.request_uri
      response = Net::HTTPFound.new('1.1', '302', 'Found')
      response['Location'] = "/#{paths.size}"
      response['Content-Length'] = '0'
      request.call(nil, response)
      response
    end

    expect { described_class.get('https://example.com/0', max_bytes: 10) }
      .to raise_error(IOError, 'Too many HTTP redirects')
    expect(paths).to eq((0..64).map { |index| "/#{index}" })
  end

  def streamed_body(url)
    body = ''.b
    expect(described_class.stream(url, max_bytes: 2) { |chunk| body << chunk }).to eq(2)
    body
  end

  def with_keep_alive_redirect(headers, reuse:)
    TCPServer.open('127.0.0.1', 0) do |server|
      port = server.addr[1]
      allow(Net::HTTP).to receive(:new).with('images.example', port, nil, nil, nil, nil)
                                       .and_wrap_original do |new_http, *args|
        new_http.call(*args).tap { |http| expect(http).to receive(:use_ssl=).with(true) }
      end
      allow(Addrinfo).to receive(:getaddrinfo)
        .with('images.example', port, nil, :STREAM)
        .and_return([Addrinfo.tcp('8.8.8.8', port)])
      allow(TCPSocket).to receive(:open).with('8.8.8.8', port, any_args).and_wrap_original do |open, _, *args, **kwargs|
        open.call('127.0.0.1', *args, **kwargs)
      end
      worker = Thread.new do
        socket = server.accept
        expect(socket.gets("\r\n\r\n")).to start_with("GET /start HTTP/1.1\r\n")
        response_headers = ['HTTP/1.1 302 Found', 'Location: /end', headers].reject(&:empty?)
        socket.write(response_headers.join("\r\n") + "\r\n\r\n")
        request = socket.gets("\r\n\r\n")
        target = request ? socket : server.accept
        expect(request || target.gets("\r\n\r\n")).to start_with("GET /end HTTP/1.1\r\n")
        target.write("HTTP/1.1 200 OK\r\nConnection: close\r\nContent-Length: 2\r\n\r\nok")
        target == socket
      ensure
        target&.close unless target == socket
        socket&.close
      end
      Timeout.timeout(5) do
        yield "https://images.example:#{port}/start"
        expect(worker.value).to eq(reuse)
      end
    ensure
      worker&.kill
      worker&.join
    end
  end

  def with_gzip_response(body, &)
    with_response("Content-Encoding: gzip\r\nContent-Length: #{body.bytesize}", body, &)
  end

  def with_response(headers, body, status: '200 OK', close_after_write: false)
    TCPServer.open('127.0.0.1', 0) do |server|
      worker = Thread.new do
        loop do
          socket = server.accept
          socket.gets("\r\n\r\n")
          socket.write("HTTP/1.1 #{status}\r\nConnection: close\r\n#{headers}\r\n\r\n", body)
          break socket.read unless close_after_write
        ensure
          socket&.close
        end
      end
      Timeout.timeout(5) do
        yield "http://127.0.0.1:#{server.addr[1]}/"
        expect(worker.value).to eq('') unless close_after_write
      end
    ensure
      worker&.kill
      worker&.join
    end
  end
end
