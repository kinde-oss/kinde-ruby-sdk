# frozen_string_literal: true

require "ipaddr"
require "json"
require "socket"
require "timeout"
require "uri"
require "httparty"
require "kinde_sdk/agent_auth/http"

module KindeSdk
  class AgentClient
    # Which network addresses count as private, and what a host name
    # resolves to. A resource on the public internet must not be able to send
    # the agent to a service inside the agent's own network.
    #
    # @api private
    module Network
      # Loopback, private, link-local, shared (RFC 6598) and unspecified addresses.
      PRIVATE_RANGES = %w[
        0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 127.0.0.0/8 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16
        ::/128 ::1/128 fc00::/7 fe80::/10
      ].map { |range| IPAddr.new(range) }.freeze

      class << self
        # @param host [String] a host name or an IP address, without brackets
        # @return [Array<String>] the IP addresses it resolves to
        # @raise [SocketError] when it does not resolve
        def addresses(host)
          Addrinfo.getaddrinfo(host, nil, nil, :STREAM).map(&:ip_address).uniq
        end

        # @param address [String] an IP address
        # @return [Boolean] true also for anything that is not an IP address
        def private?(address)
          # Without the zone of a link-local address ("fe80::1%en0").
          ip = IPAddr.new(address.to_s.partition("%").first)
          ip = ip.native if ip.ipv4_mapped?
          PRIVATE_RANGES.any? { |range| range.include?(ip) }
        rescue IPAddr::Error
          true
        end

        # @param host [String] a host as it is written in a URL, without brackets
        # @return [Boolean] whether it is a private IP address written out;
        #   false for a name, whatever it resolves to
        def private_literal?(host)
          IPAddr.new(host.to_s)
          private?(host)
        rescue IPAddr::Error
          false
        end
      end
    end

    # Every HTTP call of the agent client. Redirects are never followed, TLS
    # verification is never turned off, and nothing is logged here.
    #
    # @api private
    module Http
      # Seconds a call to an authorization server or for a metadata document
      # may take in total, from the name lookup to the last byte read.
      TIMEOUT_SECONDS = 5
      # The most such a call reads. Metadata, registration and token
      # responses are a few kilobytes.
      MAX_BYTES = 1_048_576
      METHODS = %i[get post put patch delete head options].freeze

      # What came back: +headers+ maps lower-case names to the list of values.
      Result = Struct.new(:status, :headers, :body, keyword_init: true)

      # Raised while a response is read, when it is longer than {MAX_BYTES}.
      class TooLarge < StandardError; end
      private_constant :TooLarge

      # Connects to the address that was checked, not to whatever the host
      # name resolves to a moment later. The certificate is still checked
      # against the host name.
      #
      # @api private
      class PinnedAdapter < HTTParty::ConnectionAdapter
        # @return [Net::HTTP] the connection of HTTParty, bound to the checked address
        def connection
          http = super
          address = (options[:connection_adapter_options] || {})[:address]
          http.ipaddr = address if address
          # Net::HTTP sends a GET again when the connection drops, and the
          # second answer would be read after what came of the first.
          http.max_retries = 0
          http
        end
      end

      class << self
        # A call to an authorization server or for a metadata document: a URL
        # that a server supplied. It has {TIMEOUT_SECONDS} in total (the
        # +timeout+ of HTTParty alone limits each read, so an answer that
        # keeps trickling in would never end), reads at most {MAX_BYTES}, and
        # does not go to a private or loopback address unless the resource
        # itself is on one.
        #
        # @param method [Symbol] :get or :post
        # @param url [String]
        # @param headers [Hash{String=>String}]
        # @param body [String, nil]
        # @param allow_private [#call] answers whether a private address may
        #   be called; asked only when the host resolves to one. Pass
        #   +config.method(:private_network_allowed?)+.
        # @return [Result]
        # @raise [DiscoveryError] when the address is refused
        # @raise [UnavailableError] on a timeout, a network error or an answer that is too long
        def oauth_request(method, url, allow_private:, headers: {}, body: nil)
          Timeout.timeout(TIMEOUT_SECONDS) do
            read = +""
            options = { headers: headers, timeout: TIMEOUT_SECONDS, follow_redirects: false, format: :plain,
                        stream_body: true, connection_adapter: PinnedAdapter,
                        connection_adapter_options: { address: destination(url, allow_private) } }
            options[:body] = body unless body.nil?
            response = HTTParty.public_send(method, url, **options) do |fragment|
              read << fragment.to_s
              raise TooLarge if read.bytesize > MAX_BYTES
            end
            Result.new(status: response.code, headers: header_lists(response), body: read.force_encoding(Encoding::UTF_8))
          end
        rescue TooLarge
          raise UnavailableError, "#{Url.display(url)} answered with more than #{MAX_BYTES} bytes; the answer is not used"
        rescue *KindeSdk::AgentAuth::Http::NETWORK_ERRORS
          raise UnavailableError, "#{Url.display(url)} could not be reached"
        end

        # A call to the resource itself, the URL the application configured.
        #
        # @param method [Symbol] one of {METHODS}
        # @param url [String]
        # @param headers [Hash{String=>String}]
        # @param body [String, nil]
        # @param timeout [Numeric] seconds for the whole call, from connecting
        #   to the last byte read; HTTParty alone would allow that long for
        #   each read, so an answer that trickles in would never end
        # @return [Result]
        # @raise [UnavailableError] on a timeout or network error
        def request(method, url, headers: {}, body: nil, timeout: TIMEOUT_SECONDS)
          options = { headers: headers, timeout: timeout, follow_redirects: false, format: :plain }
          options[:body] = body unless body.nil?
          response = Timeout.timeout(timeout) { HTTParty.public_send(method, url, **options) }
          Result.new(status: response.code, headers: header_lists(response), body: response.body.to_s)
        rescue *KindeSdk::AgentAuth::Http::NETWORK_ERRORS
          raise UnavailableError, "#{Url.display(url)} could not be reached"
        end

        # GETs a JSON document, with the limits of {.oauth_request}.
        #
        # @param url [String]
        # @param allow_private [#call] see {.oauth_request}
        # @return [Hash, nil] nil for a non-200 answer or a body that is not a JSON object
        # @raise [DiscoveryError] when the address is refused
        # @raise [UnavailableError] on a timeout or network error
        def get_json(url, allow_private:)
          result = oauth_request(:get, url, allow_private: allow_private, headers: { "Accept" => "application/json" })
          result.status == 200 ? parse_object(result.body) : nil
        end

        # @param body [String]
        # @return [Hash, nil] the JSON object, or nil when the body is anything else
        def parse_object(body)
          document = JSON.parse(body.to_s)
          document.is_a?(Hash) ? document : nil
        rescue JSON::ParserError
          nil
        end

        private

        # The address to connect to: one the host resolves to, after the
        # check that none of them is private. An IPv4 address when there is
        # one, as a host without IPv6 can still be given IPv6 addresses.
        def destination(url, allow_private)
          addresses = Network.addresses(URI.parse(url).hostname.to_s)
          raise SocketError, "the host has no address" if addresses.empty?

          if addresses.any? { |address| Network.private?(address) } && !allow_private.call
            raise DiscoveryError,
                  "#{Url.display(url)} is refused: it is on a private or loopback address. That is allowed only when " \
                  "resource_url is written with a loopback host or a private IP address, or allow_private_network is set"
          end
          addresses.find { |address| !address.include?(":") } || addresses.first
        end

        def header_lists(response)
          (response.headers.to_hash || {}).each_with_object({}) do |(name, values), lists|
            lists[name.to_s.downcase] = Array(values).map(&:to_s)
          end
        end
      end
    end

    # The wall clock in whole seconds, in one place so specs can move it.
    #
    # @api private
    module Clock
      # @return [Integer] seconds since the epoch
      def self.now
        Time.now.to_i
      end
    end
  end
end
