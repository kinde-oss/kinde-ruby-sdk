# frozen_string_literal: true

require "base64"
require "json"
require "net/http"
require "openssl"
require "socket"
require "timeout"
require "uri"
require "zlib"
require "httparty"

module KindeSdk
  class AgentAuth
    # The two HTTP calls the resource-server helpers make to Kinde. Every
    # network failure becomes {UnavailableError}; nothing is logged here, so no
    # token, secret or Basic header can reach a log.
    #
    # Each call has {TIMEOUT_SECONDS} in total, from the first byte sent to
    # the last byte read. The +timeout+ option of HTTParty alone does not give
    # that: it limits connecting, each write and each read separately, and
    # Net::HTTP repeats a GET once after a read timeout, so a slow answer
    # could take several times as long while a caller holds the cache lock.
    #
    # @api private
    module Http
      # Seconds one call may take in total. Also passed to HTTParty as the
      # limit of each phase.
      TIMEOUT_SECONDS = 5
      # The most one answer may hold, counted after decompression. An
      # introspection answer, a JWKS and a metadata document are a few
      # kilobytes; anything near this is not from Kinde.
      MAX_BYTES = 1_048_576
      # Includes a malformed HTTP answer (the three Net classes) and a corrupt
      # compressed body (Zlib::Error), from Kinde or from a proxy in between.
      NETWORK_ERRORS = [
        Timeout::Error, SocketError, SystemCallError, IOError,
        OpenSSL::SSL::SSLError, HTTParty::Error,
        Net::ProtocolError, Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error
      ].freeze

      # Raised while an answer is read, when it is longer than {MAX_BYTES}.
      class TooLarge < StandardError; end
      private_constant :TooLarge

      class << self
        # POSTs a form to Kinde with the application's Basic credentials.
        #
        # @param url [String]
        # @param params [Hash] form fields
        # @param config [Config]
        # @return [Array(Integer, String)] status code and raw body
        # @raise [UnavailableError] on a timeout, a network error or an answer
        #   longer than {MAX_BYTES}
        def post_form(url, params, config)
          request(
            :post, url,
            headers: {
              "Authorization" => basic_authorization(config),
              "Content-Type" => "application/x-www-form-urlencoded",
              "Accept" => "application/json"
            },
            body: URI.encode_www_form(params)
          )
        rescue TooLarge
          raise UnavailableError, "Kinde returned an unexpected response"
        rescue *NETWORK_ERRORS
          raise UnavailableError, "Kinde could not be reached"
        end

        # GETs a JSON document from Kinde.
        #
        # @param url [String]
        # @return [Hash] the document, frozen at every level
        # @raise [UnavailableError] on a timeout, network error, non-200 status,
        #   an answer longer than {MAX_BYTES} or a body that is not a JSON object
        def get_json(url)
          status, body = request(:get, url, headers: { "Accept" => "application/json" })
          raise UnavailableError, "Kinde did not return the requested document" unless status == 200

          parse_json(body)
        rescue TooLarge
          raise UnavailableError, "Kinde returned an unexpected response"
        rescue *NETWORK_ERRORS
          raise UnavailableError, "Kinde could not be reached"
        end

        # @param body [String]
        # @return [Hash] frozen at every level, so a document that is kept
        #   (the JWKS, the proxied metadata) cannot be changed by whoever reads it
        # @raise [UnavailableError] when the body is not a JSON object
        def parse_json(body)
          document = JSON.parse(body.to_s, freeze: true)
          raise UnavailableError, "Kinde returned an unexpected response" unless document.is_a?(Hash)

          document
        rescue JSON::ParserError
          raise UnavailableError, "Kinde returned an unexpected response"
        end

        private

        # One request, read piece by piece so that an answer longer than
        # {MAX_BYTES} is given up on instead of being held in memory. The
        # pieces arrive decompressed, so the limit is on what would be kept.
        #
        # @return [Array(Integer, String)] status code and raw body
        def request(method, url, **options)
          read = +""
          response = within_deadline do
            HTTParty.public_send(method, url, timeout: TIMEOUT_SECONDS, follow_redirects: false, format: :plain,
                                              stream_body: true, **options) do |fragment|
              read << fragment.to_s
              raise TooLarge if read.bytesize > MAX_BYTES
            end
          end
          [response.code, read.force_encoding(Encoding::UTF_8)]
        end

        # Runs one request with {TIMEOUT_SECONDS} for all of it. Past that,
        # Timeout::Error is raised in this thread and the callers above turn
        # it into {UnavailableError}; the connection is not reused, so nothing
        # half-read is left behind.
        def within_deadline(&block)
          Timeout.timeout(TIMEOUT_SECONDS, &block)
        end

        # RFC 6749 section 2.3.1: both parts are form-urlencoded before base64.
        def basic_authorization(config)
          id = URI.encode_www_form_component(config.client_id)
          secret = URI.encode_www_form_component(config.client_secret)
          "Basic #{Base64.strict_encode64("#{id}:#{secret}")}"
        end
      end
    end
  end
end
