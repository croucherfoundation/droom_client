require "base64"
require "digest"
require "faraday"
require "json"
require "openssl"
require "uri"

module DroomClient
  class CswStaffAuthentication
    class Invalid < StandardError; end
    class Unavailable < StandardError; end

    def initialize(settings:, api_url: ENV["DROOM_API_URL"], origin: ENV["DROOM_URL"], dashboard_url: ENV["CSW_DASHBOARD_URL"], secret: ENV["DROOM_AUTH_SECRET"])
      @settings, @api_url, @origin, @dashboard_url, @secret = settings, api_url, origin, dashboard_url, secret
    end

    def callback_url
      validate_configuration!
      "#{@dashboard_url}/api/csw/staff-authentication/callback"
    end

    def authorization_url(callback_url:, state:, verifier:)
      validate_configuration!
      unless callback_url == self.callback_url && @settings.allowed_csw_callback_urls.include?(callback_url)
        raise Invalid, "CSW callback is not approved"
      end
      query = URI.encode_www_form(callback_url: callback_url, state: state, challenge: challenge(verifier))
      "#{@origin.delete_suffix("/")}/csw/staff-authentication/authorize?#{query}"
    end

    def redeem(code:, callback_url:, verifier:)
      post("redeem", code: code, callback_url: callback_url, verifier: verifier)
    end

    def verify(session_token:)
      post("verify", session_token: session_token)
    end

    def sign_out(session_token:)
      post("sign_out", session_token: session_token)
    end

    private

    def challenge(verifier)
      Base64.urlsafe_encode64(Digest::SHA256.digest(verifier), padding: false)
    end

    def validate_configuration!
      unless @settings&.staff_login_enabled == true
        raise Unavailable, "CSW staff login is disabled"
      end
      ttl = @settings.handoff_ttl_seconds
      unless ttl.is_a?(Integer) && ttl.between?(1, 60)
        raise Unavailable, "Staff handoff lifetime must be 1 to 60 seconds"
      end
      origins = @settings.allowed_croucher_origins
      callbacks = @settings.allowed_csw_callback_urls
      unless origins.is_a?(Array) && origins.any? && callbacks.is_a?(Array) && callbacks.any?
        raise Unavailable, "Staff authentication allowlists are required"
      end
      origins.each { |value| validate_url!(value, origin: true) }
      callbacks.each { |value| validate_url!(value) }
      validate_url!(@origin, origin: true)
      @origin = @origin.delete_suffix("/")
      unless origins.include?(@origin)
        raise Unavailable, "DROOM_URL origin is not approved"
      end
      validate_url!(@dashboard_url, origin: true)
      @dashboard_url = @dashboard_url.delete_suffix("/")
      unless callbacks.include?("#{@dashboard_url}/api/csw/staff-authentication/callback")
        raise Unavailable, "CSW_DASHBOARD_URL callback is not approved"
      end
      unless @secret.is_a?(String) && !@secret.empty?
        raise Unavailable, "DROOM_AUTH_SECRET is required"
      end
      api = URI.parse(@api_url.to_s)
      unless api.is_a?(URI::HTTP) && api.host && !api.userinfo && !api.query && !api.fragment
        raise Unavailable, "DROOM_API_URL is required"
      end
    rescue URI::InvalidURIError
      raise Unavailable, "Invalid staff authentication URL"
    end

    def validate_url!(value, origin: false)
      uri = URI.parse(value.to_s)
      unless value.is_a?(String) && uri.is_a?(URI::HTTPS) && uri.host && !uri.host.include?("*") &&
          !uri.userinfo && !uri.query && !uri.fragment
        raise Unavailable, "Staff authentication URLs must use HTTPS"
      end
      if origin && !["", "/"].include?(uri.path)
        raise Unavailable, "Croucher authentication origin must not contain a path"
      end
    end

    def post(action, body)
      validate_configuration!
      credential = OpenSSL::HMAC.hexdigest("SHA256", @secret, "csw-staff-authentication-v1")
      connection = Faraday.new(url: @api_url) do |http|
        http.request :json
        http.options.timeout = 10
        http.options.open_timeout = 3
        http.adapter Faraday.default_adapter
      end
      response = connection.post("/api/csw/staff-authentication/#{action}", body, "Authorization" => "Bearer #{credential}")
      raise Invalid, "Croucher staff session is invalid" if [401, 403].include?(response.status)
      raise Unavailable, "Croucher staff authentication returned HTTP #{response.status}" unless response.status == 200
      raise Unavailable, "Invalid Croucher staff authentication response" unless response.body.is_a?(String)

      value = JSON.parse(response.body)
      if action == "sign_out"
        unless value.is_a?(Hash) && value["signed_out"] == true
          raise Unavailable, "Croucher staff sign-out was not confirmed"
        end
        return { "signed_out" => true }
      end
      profile = value["profile"] if value.is_a?(Hash)
      unless value.is_a?(Hash) && value["session_token"].is_a?(String) &&
          !value["session_token"].empty? && value["session_token"].bytesize <= 512 && profile.is_a?(Hash) &&
          profile["display_name"].is_a?(String) && profile["account_url"].is_a?(String)
        raise Unavailable, "Invalid Croucher staff authentication response"
      end
      validate_url!(profile["account_url"])
      account = URI.parse(profile["account_url"])
      account_origin = "#{account.scheme}://#{account.host}#{account.port == 443 ? "" : ":#{account.port}"}"
      unless @settings.allowed_croucher_origins.include?(account_origin)
        raise Unavailable, "Croucher profile origin is not approved"
      end
      unless profile["profile_image_url"].nil?
        image = profile["profile_image_url"]
        image_uri = URI.parse(image.to_s)
        unless image.is_a?(String) && image_uri.is_a?(URI::HTTPS) && image_uri.host &&
            !image_uri.host.include?("*") && !image_uri.userinfo && !image_uri.fragment
          raise Unavailable, "Invalid Croucher staff profile image URL"
        end
      end
      { "session_token" => value["session_token"],
        "profile" => profile.slice("display_name", "account_url", "profile_image_url") }
    rescue Faraday::Error, JSON::ParserError, URI::InvalidURIError
      raise Unavailable, "Could not reach Croucher staff authentication"
    end
  end
end
