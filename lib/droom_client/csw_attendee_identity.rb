require "faraday"
require "json"
require "openssl"
require "securerandom"
require "uri"
require "active_support/message_verifier"
require "active_support/core_ext/numeric/time"

module DroomClient
  class CswAttendeeIdentity
    class Refused < StandardError; end
    class Unavailable < StandardError; end
    class LinkRequired < Refused
      attr_reader :authorization_url

      def initialize(url)
        @authorization_url = url
        super("Sign in to your existing Croucher account once to link it, then return and try Apply again.")
      end
    end

    def self.resolve(attendee:, settings: Settings.csw_authentication)
      raise Unavailable, "Identity linking is disabled" unless settings&.identity_linking_enabled == true
      origin = ENV.fetch("DROOM_URL").delete_suffix("/")
      uri = URI.parse(origin)
      origins = settings.allowed_croucher_origins
      unless uri.is_a?(URI::HTTPS) && uri.host && !uri.userinfo && !uri.query && !uri.fragment && uri.path.empty? &&
          origins.is_a?(Array) && origins.include?(origin)
        raise Unavailable, "DROOM_URL is not an approved HTTPS origin"
      end
      secret = ENV["DROOM_AUTH_SECRET"].presence || Settings.auth&.secret
      raise Unavailable, "Shared authentication is not configured" if secret.blank?

      verifier = ActiveSupport::MessageVerifier.new(
        OpenSSL::HMAC.digest("SHA256", secret, "csw-attendee-identity-v1"), digest: "SHA256", serializer: JSON
      )
      token = verifier.generate({
        "attendee_id" => attendee.id.to_s, "email" => attendee.email,
        "given_name" => attendee.first_name, "family_name" => attendee.last_name,
        "user_uid" => attendee.user_uid, "confirmed" => attendee.confirmed?,
        "audience" => origin, "jti" => SecureRandom.hex(32)
      }, expires_in: 60.seconds, purpose: "csw-attendee-identity")
      api_url = ENV.fetch("DROOM_API_URL")
      api = URI.parse(api_url)
      unless api.is_a?(URI::HTTP) && api.host && !api.userinfo && !api.query && !api.fragment
        raise Unavailable, "DROOM_API_URL is invalid"
      end
      connection = Faraday.new(url: api_url, request: { timeout: 10, open_timeout: 3 }) do |http|
        http.request :json
        http.adapter Faraday.default_adapter
      end
      response = connection.post("/api/csw/attendee-identity", { token: token })
      raise Refused, "Your account link needs attention. Please contact us." if [401, 409, 422].include?(response.status)
      raise Unavailable, "Croucher account service returned HTTP #{response.status}" unless response.status == 200

      data = JSON.parse(response.body)
      raise Unavailable, "Invalid Croucher identity response" unless data.is_a?(Hash)
      if data["status"] == "link_required"
        url = data["authorization_url"]
        unless url.is_a?(String) && url.match?(%r{\A#{Regexp.escape(origin)}/csw/account-link\?code=[0-9a-f]{64}\z})
          raise Unavailable, "Invalid account-link destination"
        end
        raise LinkRequired, url
      end
      uid = data["uid"]
      raise Unavailable, "Invalid Croucher identity response" unless data["status"] == "ready" && uid.is_a?(String) && uid.present?
      uid
    rescue Faraday::Error, JSON::ParserError, KeyError, URI::InvalidURIError, TypeError => error
      raise Unavailable, "Croucher identity service failed (#{error.class.name})"
    end
  end
end
