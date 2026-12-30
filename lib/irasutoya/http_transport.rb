# frozen_string_literal: true

require 'English'
require 'timeout'
require 'zlib'
require 'irasutoya/fetch_deadline'

module Irasutoya
  class PinnedConnectionError < StandardError; end
  class ResponseTooLargeError < StandardError; end

  module ResponseStatus
    def self.complete_success?(response)
      response.is_a?(Net::HTTPSuccess) && !unsolicited_partial?(response.code)
    end

    def self.unsolicited_partial?(code)
      code == '206'
    end
  end
  private_constant :ResponseStatus

  module ChunkedReadGuard
    MAX_FRAMING_BYTES = 10 * 1024 * 1024

    def with_chunk_framing_budget
      @framing_remaining = MAX_FRAMING_BYTES
      yield
    ensure
      @framing_remaining = nil
    end

    def readuntil(terminator, *, limit: nil)
      remaining = @framing_remaining
      return super unless remaining # steep:ignore UnexpectedSuper

      framing_limit_exceeded if remaining.zero?
      bounded_limit = [remaining, limit || remaining].min
      line = super(terminator, *, limit: bounded_limit) # steep:ignore UnexpectedSuper, UnknownRecordKey
      @framing_remaining = remaining - line.bytesize
      line
    rescue Net::ReadLimitExceeded
      framing_limit_exceeded if bounded_limit && bounded_limit == remaining
      raise
    end

    def read(length, *args)
      abort_chunk_cleanup
      # Net::HTTP passes a destination for payload reads and omits it for chunk terminators.
      terminator = @framing_remaining && args.empty?
      count_chunk_terminator(length) if terminator
      result = super # steep:ignore UnexpectedSuper
      validate_chunk_terminator(result) if terminator
      result
    rescue StandardError => e
      @chunk_read_error = e if @framing_remaining && !args.empty?
      raise
    end

    private

    def count_chunk_terminator(length)
      return unless (remaining = @framing_remaining)

      framing_limit_exceeded if length > remaining
      @framing_remaining = remaining - length
    end

    def framing_limit_exceeded
      close
      raise ResponseTooLargeError, "HTTP chunk framing exceeds the #{MAX_FRAMING_BYTES}-byte limit"
    end

    def validate_chunk_terminator(bytes)
      return if bytes == "\r\n"

      close
      raise Net::HTTPBadResponse, 'Invalid HTTP chunk terminator'
    end

    def abort_chunk_cleanup
      # Net::HTTP reads the chunk terminator in an ensure block.
      error = $ERROR_INFO
      read_error = @chunk_read_error
      @chunk_read_error = nil
      return unless error && (error.is_a?(FetchDeadlineExceeded) || read_error.equal?(error) || closed?)

      close unless closed?
      raise error
    end
  end

  class ProxyDecisions
    TTL = 5.0
    MAX_ENTRIES = 32
    PROXY_SETTINGS = %w[
      http_proxy HTTP_PROXY https_proxy HTTPS_PROXY no_proxy NO_PROXY
      cgi_http_proxy CGI_HTTP_PROXY request_method REQUEST_METHOD
    ].freeze

    def resolve(uri)
      settings = ENV.slice(*PROXY_SETTINGS)
      # @type var key: destination
      key = [uri.scheme, uri.hostname, uri.port]
      decision = @lock.synchronize { @entries[key] }
      return decision[2] if decision && decision[0] == settings && decision[1] > monotonic_time

      find_proxy(uri, settings).tap { |proxy| remember(key, settings, proxy) }
    end

    def initialize
      @lock = Mutex.new
      @entries = {}
    end

    private

    def remember(key, settings, proxy)
      @lock.synchronize do
        @entries.delete(key)
        @entries.shift if @entries.size >= MAX_ENTRIES
        @entries[key] = [settings, monotonic_time + TTL, proxy]
      end
    end

    def monotonic_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    def find_proxy(uri, settings)
      # Use the case-insensitive environment lookup on Windows.
      env = File::ALT_SEPARATOR ? ENV : settings
      proxy = parse_proxy(uri, env)
      return proxy unless uri.scheme == 'https' && proxy.nil?

      # Preserve the HTTP fallback for TLS while keeping the destination port for no_proxy.
      parse_proxy(URI::HTTP.new('http', nil, uri.host, uri.port, nil, nil, nil, nil, nil), env)
    end

    def parse_proxy(uri, env)
      proxy = uri.find_proxy(env)
      raise URI::InvalidURIError if proxy && proxy.scheme == 'http' && proxy.hostname.to_s.empty?

      proxy
    rescue URI::Error
      raise "Invalid #{uri.scheme}_proxy configuration", cause: nil
    end
  end

  class ResponseByteBudget
    attr_reader :bytes

    def initialize(http, max_bytes)
      @http = http
      @max_bytes = max_bytes
      @bytes = 0
    end

    def consume(chunk)
      @bytes += chunk.bytesize
      return if @bytes <= @max_bytes

      @http.finish
      raise ResponseTooLargeError, "HTTP response exceeds the #{@max_bytes}-byte limit"
    end
  end

  module EncodedResponseBody
    def self.decoder_for(response)
      return unless response.decode_content
      return if response['content-range'] && !ResponseStatus.complete_success?(response)

      case response['content-encoding']&.downcase
      when 'gzip', 'x-gzip' then GzipResponse
      when 'deflate' then DeflateResponse
      end
    end

    def self.read(http, response, decoder, max_bytes, &)
      inflater = Zlib::Inflate.new(decoder.window_bits)
      response.decode_content = false
      read_chunks(http, response, max_bytes) { |chunk| decoder.inflate_chunk(inflater, chunk, &) }
      inflater.finish if response.class.body_permitted? && !inflater.finished?
    rescue Zlib::Error
      http.finish
      raise
    ensure
      inflater&.close
    end

    def self.update_headers(response, bytes)
      response.delete('content-encoding')
      response['content-length'] = bytes.to_s if response['content-length']
    end

    def self.read_chunks(http, response, max_bytes)
      budget = ResponseByteBudget.new(http, max_bytes)
      response.read_body do |chunk|
        budget.consume(chunk)
        yield chunk
      end
    end

    private_class_method :read_chunks
  end

  module GzipResponse
    def self.window_bits
      Zlib::MAX_WBITS + 16
    end

    def self.inflate_chunk(inflater, chunk, &)
      offset = 0
      slice_size = 32
      while (input = chunk.byteslice(offset, slice_size)) && !input.empty?
        inflater.reset if inflater.finished?
        offset += inflate_slice(inflater, input, &)
        # Grow within a member and limit lookahead when starting the next one.
        slice_size = inflater.finished? ? 32 : slice_size * 2
      end
    end

    def self.inflate_slice(inflater, input)
      consumed_before = inflater.total_in
      inflater.inflate(input) do |decoded|
        yield decoded
        nil
      end
      inflater.total_in - consumed_before
    end

    private_class_method :inflate_slice
  end

  module DeflateResponse
    def self.window_bits
      # Match Net::HTTP's zlib and gzip autodetection.
      Zlib::MAX_WBITS + 32
    end

    def self.inflate_chunk(inflater, chunk)
      return if chunk.empty?

      raise Zlib::DataError, 'Trailing bytes after deflate stream' if inflater.finished?

      consumed_before = inflater.total_in
      inflater.inflate(chunk) do |decoded|
        yield decoded
        nil
      end
      return unless inflater.finished? && inflater.total_in - consumed_before < chunk.bytesize

      raise Zlib::DataError, 'Trailing bytes after deflate stream'
    end
  end

  class SessionWaiters
    def initialize
      @queues = {}
    end

    # The caller holds the pool lock for both waiting and notification.
    def wait(key, lock)
      waiter = ConditionVariable.new
      queue = (@queues[key] ||= {})
      queue[waiter] = true
      wait_interruptibly(waiter, lock)
      completed = true
    ensure
      finish_wait(key, queue, waiter, completed)
    end

    def notify(key)
      queue = @queues[key]
      return unless queue

      queue.shift&.first&.signal
      @queues.delete(key) if queue.empty?
    end

    def notify_all_origins
      @queues.each_key { |key| notify(key) }
    end

    private

    def wait_interruptibly(waiter, lock)
      # @type var thread: untyped
      thread = Thread
      thread.handle_interrupt(FetchDeadlineExceeded => :immediate) { waiter.wait(lock) }
    end

    def finish_wait(key, queue, waiter, completed)
      if queue.delete(waiter)
        @queues.delete(key) if queue.empty?
      elsif !completed
        # Pass on the notification if the selected waiter expired before acquiring.
        notify(key)
      end
    end
  end

  module HttpResponseBody
    def complete_empty_response(response)
      # Leave the request early so the session closes without draining the body.
      yield unless response['content-length'] == '0' && !response.key?('transfer-encoding')

      response.decode_content = false
    end

    def read_body(http, response, max_bytes)
      body = ''.b
      stream_body(http, response, max_bytes) { |chunk| body << chunk }
      body
    end

    def stream_body(http, response, max_bytes)
      budget = ResponseByteBudget.new(http, max_bytes)
      decoder = EncodedResponseBody.decoder_for(response)
      read_response_body(http, response, decoder, max_bytes) do |chunk|
        budget.consume(chunk)

        deliver_chunk(http) { yield chunk }
      end
      EncodedResponseBody.update_headers(response, budget.bytes) if decoder
      budget.bytes
    end

    private

    def deliver_chunk(http)
      yield
    rescue IOError, SystemCallError
      # Retrying would write the response into a partially written file.
      http.max_retries = 0
      # Close before Net::HTTP tries to read the chunk terminator.
      http.finish
      raise
    end

    def read_response_body(http, response, decoder, max_bytes, &)
      socket = response.instance_variable_get(:@socket)
      return read_payload(http, response, decoder, max_bytes, &) unless response.chunked? && socket

      socket.extend(ChunkedReadGuard).with_chunk_framing_budget do
        read_payload(http, response, decoder, max_bytes, &)
      end
    end

    def read_payload(http, response, decoder, max_bytes, &)
      return EncodedResponseBody.read(http, response, decoder, max_bytes, &) if decoder

      response.read_body(&)
    end
  end

  class HttpSessionPool # rubocop:disable Metrics/ClassLength
    include HttpResponseBody

    MAX_CONNECTIONS_PER_ORIGIN = 4
    MAX_TOTAL_CONNECTIONS = 16

    def request(uri, ip_address: nil, connect_deadline: nil, &)
      raise ArgumentError, 'Expected an HTTP or HTTPS host' unless uri.hostname

      # A proxy could resolve the hostname independently of the validated address.
      proxy = proxy_settings(@proxy_decisions.resolve(uri)) unless ip_address

      key = connection_key(uri, proxy, ip_address)
      with_session(key) { |session| session.request(uri, proxy, ip_address, connect_deadline, &) }
    end

    def preferred_pinned_address(uri, ip_addresses)
      @lock.synchronize do
        now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
        ip_addresses.find do |ip_address|
          key = connection_key(uri, nil, ip_address)
          reusable_idle_session(@sessions.fetch(key, []), now)
        end
      end
    end

    def close_inherited_connections
      @sessions.each_value { |sessions| sessions.each(&:close_inherited_connection) }
      initialize(max_connections: @max_connections, max_total_connections: @max_total_connections)
    end

    def initialize(max_connections: MAX_CONNECTIONS_PER_ORIGIN, max_total_connections: MAX_TOTAL_CONNECTIONS)
      @max_connections = connection_limit(max_connections)
      @max_total_connections = connection_limit(max_total_connections)
      @lock = Mutex.new
      @waiters = SessionWaiters.new
      @sessions = {}
      @idle_sessions = {}
      @cleanup_ready = ConditionVariable.new
      @cleanup_thread = nil
      @proxy_decisions = ProxyDecisions.new
    end

    private

    def proxy_settings(proxy)
      return unless proxy
      raise "Unsupported proxy scheme: #{proxy.scheme}" unless proxy.scheme == 'http'

      user, password = [proxy.user, proxy.password].map do |value|
        URI.decode_uri_component(value) if value
      end
      [proxy.hostname&.downcase, proxy.port, user, password]
    end

    def connection_key(uri, proxy, ip_address)
      origin = [Process.pid, uri.scheme, uri.hostname&.downcase, uri.port, proxy] # : origin
      [origin, ip_address]
    end

    def connection_limit(limit)
      raise ArgumentError, 'Connection limit must be a positive integer' unless limit.is_a?(Integer) && limit.positive?

      limit
    end

    def with_session(key)
      # @type var thread: untyped
      thread = Thread
      thread.handle_interrupt(FetchDeadlineExceeded => :never) do
        session = acquire_session(key)
        begin
          thread.handle_interrupt(FetchDeadlineExceeded => :immediate) { yield session }
        ensure
          release_session(key, session)
        end
      end
    end

    def acquire_session(key)
      @lock.synchronize do
        loop do
          session = available_session(key)
          return session if session

          @waiters.wait(key[0], @lock)
        end
      end
    end

    def available_session(key)
      sessions = @sessions.fetch(key, [])
      session = idle_session(sessions)
      return session.tap { @idle_sessions.delete(session) } if session

      new_session(key[0])&.tap { |created| (@sessions[key] ||= []) << created }
    end

    def idle_session(sessions)
      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      reusable_idle_session(sessions, now) || sessions.find { |session| @idle_sessions.key?(session) }&.tap(&:close)
    end

    def reusable_idle_session(sessions, now)
      sessions.find do |session|
        idle = @idle_sessions[session]
        idle && idle[1] > now && session.reusable_connection?
      end
    end

    def full?
      @sessions.values.sum(&:size) >= @max_total_connections
    end

    def new_session(origin)
      if origin_full?(origin)
        idle = @idle_sessions.select { |_, (key, _expires_at)| key[0] == origin }
        return unless evict_idle_session(idle)
      elsif full?
        return unless evict_idle_session(@idle_sessions)
      end
      HttpSession.new
    end

    def origin_full?(origin)
      @sessions.sum { |key, sessions| key[0] == origin ? sessions.size : 0 } >= @max_connections
    end

    def evict_idle_session(idle)
      entry = idle.find { |session, _| !session.reusable_connection? } || idle.first
      return unless entry

      session, (key,) = entry
      session.tap { close_idle_session(key, session) }
    end

    def release_session(key, session)
      @lock.synchronize do
        @idle_sessions[session] = [key, Process.clock_gettime(Process::CLOCK_MONOTONIC) + HttpSession::IDLE_TIMEOUT]
        @cleanup_thread ||= Thread.new { close_expired_sessions }
        @cleanup_ready.signal
        full? ? @waiters.notify_all_origins : @waiters.notify(key[0])
      end
    end

    def close_idle_session(key, session)
      session.close
      @idle_sessions.delete(session)
      sessions = @sessions.fetch(key)
      sessions.delete(session)
      @sessions.delete(key) if sessions.empty?
    end

    def close_expired_sessions
      @lock.synchronize do
        while (entry = @idle_sessions.first)
          session, (key, expires_at) = entry
          next if waited_for_idle_expiration?(expires_at)

          close_idle_session(key, session)
          @waiters.notify_all_origins
        end
        @cleanup_thread = nil
      end
    end

    def waited_for_idle_expiration?(expires_at)
      remaining = expires_at - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      return false unless remaining.positive?

      @cleanup_ready.wait(@lock, remaining)
      true
    end
  end

  module ConnectionDeadline
    attr_writer :connect_deadline

    private

    def connect
      return super unless (deadline = @connect_deadline)

      remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
      raise Net::OpenTimeout, 'Connection deadline exceeded' unless remaining.positive?

      Timeout.timeout(remaining, Net::OpenTimeout, 'Connection deadline exceeded') { super }
    rescue OpenSSL::SSL::SSLError => e
      raise PinnedConnectionError, e.message
    end
  end

  class HttpSession
    IDLE_TIMEOUT = 5.0

    def reusable_connection?
      socket = @http&.instance_variable_get(:@socket)
      !socket.nil? && !socket.closed?
    end

    def request(uri, proxy, ip_address, connect_deadline = nil)
      response_started = false
      http = session_for(uri, proxy, ip_address, connect_deadline)
      response = http.request_get(uri.request_uri) do |reply|
        response_started = true
        yield http, reply
      end
    rescue SystemCallError, Net::OpenTimeout, EOFError => e
      raise(ip_address && !response_started ? PinnedConnectionError.new(e.message) : e)
    ensure
      # An early return or exception can leave an unread body on the wire.
      close unless response
    end

    def close
      @http.finish if @http&.started?
    end

    def close_inherited_connection
      # Close only the child's descriptor so TLS shutdown cannot affect the parent.
      buffered_socket = @http&.instance_variable_get(:@socket)
      socket = buffered_socket&.io&.to_io
      socket.close if socket && !socket.closed?
    end

    private

    def session_for(uri, proxy, ip_address, connect_deadline)
      unless @http&.started?
        @http = build_http(uri, proxy)
        if ip_address
          @http.extend(ConnectionDeadline)
          @http.ipaddr = ip_address
        end
      end
      @http.connect_deadline = connect_deadline if ip_address
      @http.start unless @http.started?
      @http
    end

    def build_http(uri, proxy)
      host, port, user, password = proxy
      Net::HTTP.new(uri.hostname, uri.port, host, port, user, password).tap do |http|
        http.use_ssl = uri.scheme == 'https'
        http.ignore_eof = false
        http.keep_alive_timeout = IDLE_TIMEOUT
      end
    end
  end

  HTTP_TRANSPORT = HttpSessionPool.new

  module ForkCleanup
    def _fork
      super.tap { |pid| HTTP_TRANSPORT.close_inherited_connections if pid.zero? } # steep:ignore UnexpectedSuper
    end
  end

  Process.singleton_class.prepend(ForkCleanup) if Process.respond_to?(:_fork)
  private_constant :PinnedConnectionError, :ChunkedReadGuard, :ProxyDecisions, :ResponseByteBudget,
                   :EncodedResponseBody, :GzipResponse, :DeflateResponse, :SessionWaiters, :HttpSessionPool,
                   :ConnectionDeadline, :HttpSession, :HTTP_TRANSPORT, :ForkCleanup
end
