# frozen_string_literal: true

RSpec.describe 'HTTP session pool' do
  let(:session_class) { Irasutoya.const_get(:HttpSession) }
  let(:pool_class) { Irasutoya.const_get(:HttpSessionPool) }
  let(:pool) { pool_class.new(max_connections: 1) }
  let(:deadline) { Irasutoya.const_get(:FetchDeadlineExceeded) }
  let(:uri) { URI.parse('https://example.com/a') }
  let(:direct_key) { pool.send(:connection_key, uri, nil, nil) }
  let(:proxy_key) { proxy_connection_key('http://proxy.example.com') }
  let(:workers) { [] }
  let(:waiting) { Queue.new }
  let(:waiters) { pool.instance_variable_get(:@waiters) }

  before do
    allow(waiters).to receive(:wait).and_wrap_original do |wait, key, lock|
      waiting << key
      wait.call(key, lock)
    end
  end

  after { workers.each { |worker| worker.kill.join } }

  context 'with idle pinned sessions awaiting cleanup' do
    let(:pool) { pool_class.new(max_connections: 2) }
    let(:address) { '8.8.8.8' }
    let(:key) { pool.send(:connection_key, uri, nil, address) }

    before do
      allow(Process).to receive(:clock_gettime).and_call_original
      allow(Process).to receive(:clock_gettime).with(Process::CLOCK_MONOTONIC).and_return(10.0)
    end

    it 'checks out the unexpired connection even when an expired socket is open first' do
      add_idle_session(9.0)
      current = add_idle_session(14.0)

      expect(pool.preferred_pinned_address(uri, [address])).to eq(address)
      expect(pool.send(:available_session, key)).to equal(current)
    end

    it 'reclaims an expired slot without preferring its address or reusing its socket' do
      expired = add_idle_session(10.0)

      expect(pool.preferred_pinned_address(uri, [address])).to be_nil
      expect(expired).to receive(:close)
      expect(pool.send(:available_session, key)).to equal(expired)
    end

    def add_idle_session(expires_at)
      session = instance_double(session_class, reusable_connection?: true)
      (pool.instance_variable_get(:@sessions)[key] ||= []) << session
      pool.instance_variable_get(:@idle_sessions)[session] = [key, expires_at]
      session
    end
  end

  it 'waits for and reuses a session when only the hostname case differs' do
    _, held, release = start_request(direct_key)
    first_session = held.pop(timeout: 2)
    expect(first_session).to be_a(session_class)

    uppercase_key = pool.send(:connection_key, URI.parse('https://EXAMPLE.COM/a'), nil, nil)
    _, competing, _ = start_request(uppercase_key)
    expect(waiting.pop(timeout: 2)).to eq(direct_key.first)
    expect(competing).to be_empty

    release << true
    expect(competing.pop(timeout: 2)).to equal(first_session)
  end

  it 'waits for and reuses the same session when the proxy gains a trailing slash' do
    _, held, release = start_request(proxy_key)
    session = held.pop(timeout: 2)
    expect(session).to be_a(session_class)
    allow(session).to receive(:reusable_connection?).and_return(true)
    expect(session).not_to receive(:close)

    _, competing, _ = start_request(proxy_connection_key('http://proxy.example.com/'))
    expect(waiting.pop(timeout: 2)).to eq(proxy_key.first)
    expect(competing).to be_empty

    release << true
    expect(competing.pop(timeout: 2)).to equal(session)
  end

  it 'matches normalized proxy hosts, default ports and decoded credentials' do
    key = proxy_connection_key('http://user:p+ss@proxy.example.com')
    expect(proxy_connection_key('http://%75ser:p%2Bss@PROXY.example.com:80/path?q=1#fragment')).to eq(key)
  end

  it 'isolates different proxy hosts, ports, users and passwords' do
    keys = %w[
      http://user:pass@proxy.example.com
      http://user:pass@other.example.com
      http://user:pass@proxy.example.com:8080
      http://other:pass@proxy.example.com
      http://user:other@proxy.example.com
    ].map { |url| proxy_connection_key(url) }

    expect(keys.uniq.size).to eq(keys.size)
  end

  it 'signals only one waiter for each released session on the same origin' do
    _, held, release = start_request(direct_key)
    _, proxy_held, proxy_release = start_request(proxy_key)
    expect(held.pop(timeout: 2)).to be_a(session_class)
    expect(proxy_held.pop(timeout: 2)).to be_a(session_class)

    (_, first, finish_first), first_waiter = queue_request(direct_key)
    (_, second, _), second_waiter = queue_request(direct_key)
    (_, proxy, _), proxy_waiter = queue_request(proxy_key)

    release << true
    expect(first.pop(timeout: 2)).to be_a(session_class)
    expect(first_waiter).to have_received(:signal).once
    [second_waiter, proxy_waiter].each do |waiter|
      expect(waiter).not_to have_received(:signal)
      expect(waiter).not_to have_received(:broadcast)
    end

    finish_first << true
    proxy_release << true
    expect(second.pop(timeout: 2)).to be_a(session_class)
    expect(proxy.pop(timeout: 2)).to be_a(session_class)
  end

  it 'shares capacity across pinned addresses and replaces the released session' do
    first_key = [direct_key.first, '8.8.8.8']
    second_key = [direct_key.first, '8.8.4.4']
    _, held, release = start_request(first_key)
    first_session = held.pop(timeout: 2)
    expect(first_session).to be_a(session_class)

    (_, competing, _), = queue_request(second_key)
    other_origin = [[Process.pid, 'https', 'other.example.com', 443, nil], '8.8.4.4']
    _, independent, _ = start_request(other_origin)
    expect(independent.pop(timeout: 2)).to be_a(session_class)

    expect(first_session).to receive(:close).and_call_original
    release << true
    second_session = competing.pop(timeout: 2)
    expect(second_session).to be_a(session_class)
    expect(second_session).not_to equal(first_session)
  end

  it 'passes the notification on if the selected waiter reaches its fetch deadline' do
    _, held, release = start_request(direct_key)
    expect(held.pop(timeout: 2)).to be_a(session_class)
    (expiring, result, _), selected = queue_request(direct_key)
    (_, remaining, _), = queue_request(direct_key)

    # Deliver the deadline while the release still holds the pool lock.
    allow(selected).to receive(:signal).and_wrap_original do |signal|
      expiring.raise(deadline)
      signal.call
    end

    release << true
    expect(result.pop(timeout: 2)).to eq(:expired)
    expect(remaining.pop(timeout: 2)).to be_a(session_class)
  end

  context 'at the pool-wide limit' do
    let(:pool) { pool_class.new(max_total_connections: 1) }

    it 'wakes a waiter for another origin when a session is released' do
      _, held, release = start_request(direct_key)
      expect(held.pop(timeout: 2)).to be_a(session_class)

      (_, competing, _), = queue_request(proxy_key)
      release << true

      expect(competing.pop(timeout: 2)).to be_a(session_class)
    end

    it 'counts a cross-origin wait toward the fetch deadline' do
      _, held, _ = start_request(direct_key)
      expect(held.pop(timeout: 2)).to be_a(session_class)

      fetch_deadline = Irasutoya.const_get(:FetchDeadline)
      stub_const('Irasutoya::FetchDeadline::DEFAULT_TIMEOUT', 0.1)
      expect do
        fetch_deadline.with_timeout { pool.send(:with_session, proxy_key) { raise 'Unexpected checkout' } }
      end.to raise_error(Timeout::Error)
    end
  end

  it 'bounds retained sessions and uses one cleanup thread across a burst of origins' do
    threads = Thread.list
    limit = pool_class::MAX_TOTAL_CONNECTIONS
    (limit * 2).times do |index|
      key = [[Process.pid, 'https', "site-#{index}.example.com", 443, nil], nil]
      pool.send(:with_session, key) { nil }
      expect(pool.instance_variable_get(:@sessions).values.sum(&:size)).to be <= limit
      expect((Thread.list - threads).size).to eq(1)
    end
  end

  def proxy_connection_key(url)
    proxy = pool.send(:proxy_settings, URI.parse(url))
    pool.send(:connection_key, uri, proxy, nil)
  end

  def start_request(key)
    result = Queue.new
    release = Queue.new
    worker = Thread.new do
      pool.send(:with_session, key) do |session|
        result << session
        release.pop
      end
    rescue deadline
      result << :expired
    end
    workers << worker
    [worker, result, release]
  end

  def queue_request(key)
    request = start_request(key)
    origin_key = key.first
    expect(waiting.pop(timeout: 2)).to eq(origin_key)
    lock = pool.instance_variable_get(:@lock)
    waiter = lock.synchronize { waiters.instance_variable_get(:@queues).fetch(origin_key).keys.last }
    allow(waiter).to receive(:signal).and_call_original
    allow(waiter).to receive(:broadcast).and_call_original
    [request, waiter]
  end
end
