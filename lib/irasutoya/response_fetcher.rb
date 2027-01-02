# frozen_string_literal: true

require 'ipaddr'
require 'socket'

module Irasutoya
  module ImageDestination
    BLOCKED_NETWORKS = %w[
      0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12
      192.0.0.0/24 192.0.2.0/24 192.168.0.0/16 198.18.0.0/15 198.51.100.0/24 203.0.113.0/24 224.0.0.0/3
      2001::/32 2001:db8::/32 2002::/16 3fff::/20
    ].map { |network| IPAddr.new(network) }.freeze
    GLOBAL_IPV6 = IPAddr.new('2000::/3').freeze

    def self.resolve(uri)
      host = uri.hostname or raise ArgumentError, 'Expected an HTTP or HTTPS host'

      addresses = Addrinfo.getaddrinfo(host, uri.port, nil, :STREAM).map(&:ip_address)
      return addresses.uniq if !addresses.empty? && addresses.all? { |ip| public_address?(IPAddr.new(ip).native) }

      raise ArgumentError, "Image destination must resolve to public IP addresses: #{host}"
    end

    def self.public_address?(address)
      (address.ipv4? || GLOBAL_IPV6.include?(address)) && BLOCKED_NETWORKS.none? { |network| network.include?(address) }
    end
    private_class_method :public_address?
  end
  private_constant :ImageDestination

  module ResponseFetcher
    MAX_REDIRECTS = 64

    def self.get(url, max_bytes:, follow_redirects: true)
      fetch(url, follow_redirects, public_only: false) do |http, reply|
        [read_body(http, reply, max_bytes), reply['content-type']]
      end
    end

    def self.stream(url, max_bytes:, deadline: nil, &)
      fetch(url, true, public_only: true, deadline: deadline) do |http, reply|
        HTTP_TRANSPORT.stream_body(http, reply, max_bytes, &)
      end
    end

    def self.read_body(http, response, max_bytes)
      HTTP_TRANSPORT.read_body(http, response, max_bytes)
    end

    def self.fetch(url, follow_redirects, public_only:, deadline: nil, &)
      uri = URI.parse(url)
      raise ArgumentError, 'Expected an HTTP or HTTPS URL' unless uri.is_a?(URI::HTTP)
      raise ArgumentError, 'Expected an HTTPS image URL' if public_only && uri.scheme != 'https'

      RedirectFollower.follow(uri, MAX_REDIRECTS) do |current|
        ip_addresses = ImageDestination.resolve(current) if public_only
        request(current, follow_redirects, ip_addresses, deadline, &)
      end
    end
    private_class_method :fetch

    def self.request(uri, follow_redirects, ip_addresses, deadline, &)
      return request_at(uri, follow_redirects, nil, &) unless ip_addresses

      ip_addresses = prioritize_pinned_address(uri, ip_addresses)
      ip_addresses.each_with_index do |ip_address, index|
        connect_deadline = connection_deadline(deadline, ip_addresses.size - index)
        return request_at(uri, follow_redirects, ip_address, connect_deadline, &)
      rescue PinnedConnectionError => e
        raise(e.cause || e) if ip_address == ip_addresses.last
      end
      raise ArgumentError, 'Expected at least one validated IP address'
    end
    private_class_method :request

    def self.prioritize_pinned_address(uri, ip_addresses)
      preferred = HTTP_TRANSPORT.preferred_pinned_address(uri, ip_addresses)
      preferred ? [preferred, *ip_addresses.reject { |ip| ip == preferred }] : ip_addresses
    end
    private_class_method :prioritize_pinned_address

    def self.connection_deadline(deadline, remaining_addresses)
      return unless deadline && remaining_addresses > 1

      now = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      now + ((deadline - now) / remaining_addresses)
    end
    private_class_method :connection_deadline

    def self.request_at(uri, follow_redirects, ip_address, deadline = nil)
      # @type var results: Array[Result]
      results = []
      response = HTTP_TRANSPORT.request(uri, ip_address: ip_address, connect_deadline: deadline) do |http, reply|
        if follow_redirects && RedirectFollower::REDIRECT_CODES.include?(reply.code)
          next HTTP_TRANSPORT.complete_empty_response(reply) { return redirect(uri, reply) }
        end

        validate_response(reply)
        results << yield(http, reply)
      end
      return redirect(uri, response) if follow_redirects && RedirectFollower::REDIRECT_CODES.include?(response.code)

      results.fetch(0) { raise IOError, 'HTTP response body was not read' }
    end
    private_class_method :request_at

    def self.validate_response(reply)
      raise Net::HTTPError.new('206 Partial Content', reply) if ResponseStatus.unsolicited_partial?(reply.code)

      reply.value
    end
    private_class_method :validate_response

    def self.redirect(uri, reply)
      location = reply['location']
      return RedirectFollower::Redirect.new(redirect_uri(uri, location)) unless location.nil? || location.strip.empty?

      raise IOError, "HTTP redirect (#{reply.code}) with missing or blank Location header"
    end
    private_class_method :redirect

    # Allows any HTTP(S) host but rejects an https -> http scheme downgrade. HttpDocument applies
    # a stricter, trusted-host-only policy instead; see Modules::HasDocumentFetcher::HttpDocument.
    def self.redirect_uri(uri, location)
      target = uri + location
      return target if target.is_a?(URI::HTTP) && (uri.scheme == 'http' || target.scheme == 'https')

      raise IOError, "HTTP redirect to unsupported scheme: #{target.scheme}"
    rescue URI::Error
      raise IOError, 'HTTP redirect with invalid Location URI', cause: nil
    end
    private_class_method :redirect_uri
  end
end
