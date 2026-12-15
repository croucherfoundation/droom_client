require "minitest/autorun"
require "minitest/mock"
require "active_support/all"
require "ostruct"
require_relative "../../../lib/droom_client/csw_staff_authentication"

class CswStaffAuthenticationClientTest < Minitest::Test
  def setup
    @callback = "https://dashboard.croucherscienceweek.hk/api/csw/staff-authentication/callback"
    @settings = OpenStruct.new(
      staff_login_enabled: true, handoff_ttl_seconds: 60,
      allowed_croucher_origins: ["https://data.croucher.org.hk"],
      allowed_csw_callback_urls: [@callback]
    )
    @client = DroomClient::CswStaffAuthentication.new(
      settings: @settings, api_url: "https://data.croucher.org.hk",
      origin: "https://data.croucher.org.hk",
      dashboard_url: "https://dashboard.croucherscienceweek.hk", secret: "test-secret"
    )
    @identity = {
      session_token: "central-session",
      profile: { display_name: "Staff", account_url: "https://data.croucher.org.hk/users/uid/edit", extra: "not-for-browser" }
    }
  end

  def with_response(status, body, action: "verify")
    stubs = Faraday::Adapter::Test::Stubs.new do |stub|
      stub.post("/api/csw/staff-authentication/#{action}") do |environment|
        assert_equal "Bearer #{OpenSSL::HMAC.hexdigest("SHA256", "test-secret", "csw-staff-authentication-v1")}", environment.request_headers["Authorization"]
        assert_equal({ "session_token" => "central-session" }, JSON.parse(environment.body))
        [status, {}, body]
      end
    end
    connection = Faraday.new do |http|
      http.request :json
      http.adapter :test, stubs
    end
    Faraday.stub(:new, ->(*) { connection }) { yield }
    stubs.verify_stubbed_calls
  end

  def test_authorization_url_has_pkce_and_never_a_session_token
    assert_equal @callback, @client.callback_url
    url = URI.parse(@client.authorization_url(callback_url: @callback, state: "b" * 64, verifier: "a" * 64))
    query = URI.decode_www_form(url.query).to_h
    assert_equal "/csw/staff-authentication/authorize", url.path
    assert_equal @callback, query["callback_url"]
    assert_equal Base64.urlsafe_encode64(Digest::SHA256.digest("a" * 64), padding: false), query["challenge"]
    refute query.key?("verifier")
    refute query.key?("session_token")
    assert_raises(DroomClient::CswStaffAuthentication::Invalid) do
      @client.authorization_url(
        callback_url: @callback.sub("dashboard.croucherscienceweek.hk", "croucherscienceweek.hk"),
        state: "b" * 64, verifier: "a" * 64
      )
    end
  end

  def test_success_strips_unexpected_profile_fields
    with_response(200, @identity.to_json) do
      assert_equal({
        "session_token" => "central-session",
        "profile" => { "display_name" => "Staff", "account_url" => "https://data.croucher.org.hk/users/uid/edit" }
      }, @client.verify(session_token: "central-session"))
    end

  end

  def test_sign_out_requires_explicit_central_confirmation
    with_response(200, '{"signed_out":true}', action: "sign_out") do
      assert_equal({ "signed_out" => true }, @client.sign_out(session_token: "central-session"))
    end
    ['{}', '{"signed_out":false}', '{"signed_out":"true"}'].each do |body|
      with_response(200, body, action: "sign_out") do
        assert_raises(DroomClient::CswStaffAuthentication::Unavailable) do
          @client.sign_out(session_token: "central-session")
        end
      end
    end
  end

  def test_revoked_session_is_distinct_from_service_failure
    with_response(401, "{}") do
      assert_raises(DroomClient::CswStaffAuthentication::Invalid) { @client.verify(session_token: "central-session") }
    end
    with_response(503, "{}") do
      assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
    end
  end

  def test_optional_profile_photo_is_preserved_and_unsafe_urls_are_rejected
    [nil, "https://croucher-private.s3.ap-southeast-1.amazonaws.com/staff.jpg?expires=123"].each do |image|
      @identity[:profile][:profile_image_url] = image
      with_response(200, @identity.to_json) do
        profile = @client.verify(session_token: "central-session").fetch("profile")
        assert_equal({ "profile_image_url" => image }, profile.slice("profile_image_url"))
      end
    end
    ["javascript:alert(1)", "http://example.test/photo.jpg", "https://user:password@example.test/photo.jpg", 123].each do |image|
      @identity[:profile][:profile_image_url] = image
      with_response(200, @identity.to_json) do
        assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
      end
    end
  end

  def test_malformed_or_unsafe_responses_are_service_errors
    [nil, "not-json", "[]", "{}", @identity.deep_merge(profile: { account_url: "https://evil.example/profile" }).to_json].each do |body|
      with_response(200, body) do
        assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
      end
    end
  end

  def test_session_token_size_limit
    @identity[:session_token] = "a" * 512
    with_response(200, @identity.to_json) do
      assert_equal @identity[:session_token], @client.verify(session_token: "central-session").fetch("session_token")
    end
    @identity[:session_token] = "a" * 513
    with_response(200, @identity.to_json) do
      assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
    end
  end

  def test_configuration_errors_do_not_make_http_requests
    @settings.allowed_croucher_origins = []
    Faraday.stub(:new, ->(*) { flunk "Invalid configuration made a request" }) do
      assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
    end
  end

  def test_network_failures_are_explicit
    Faraday.stub(:new, ->(*) { raise Faraday::ConnectionFailed, "connection refused" }) do
      assert_raises(DroomClient::CswStaffAuthentication::Unavailable) { @client.verify(session_token: "central-session") }
    end
  end
end
