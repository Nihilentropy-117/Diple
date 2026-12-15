#!/usr/bin/env ruby
# Revokes the signing certificates earlier CI runs left behind.
#
# Each TestFlight run signs on a fresh Mac, so Xcode makes a new development certificate through
# the App Store Connect key. Its private key is gone when the run ends, but the certificate stays
# and the account soon reaches its limit. Those certificates are named "Created via API"; only
# they are revoked. A certificate a person made is never touched.
#
# Needs ASC_KEY_ID, ASC_ISSUER_ID and ASC_KEY_P8 (the key's text) in the environment.
# Uses only Ruby's standard library.

require "base64"
require "json"
require "net/http"
require "openssl"

API = "https://api.appstoreconnect.apple.com"
MARK = "Created via API"
TYPES = %w[DEVELOPMENT IOS_DEVELOPMENT MAC_APP_DEVELOPMENT].freeze

def b64(data)
  Base64.urlsafe_encode64(data, padding: false)
end

# An ES256 token, as App Store Connect asks for.
def token(key_id, issuer, p8, now = Time.now.to_i)
  header = { alg: "ES256", kid: key_id, typ: "JWT" }
  claims = { iss: issuer, iat: now, exp: now + 600, aud: "appstoreconnect-v1" }
  input = "#{b64(header.to_json)}.#{b64(claims.to_json)}"
  der = OpenSSL::PKey.read(p8).dsa_sign_asn1(OpenSSL::Digest::SHA256.digest(input))
  # OpenSSL wraps the two numbers of a signature in ASN.1; a token carries them bare, 32 bytes each.
  raw = OpenSSL::ASN1.decode(der).value.map { |n| n.value.to_s(2).rjust(32, "\0") }.join
  "#{input}.#{b64(raw)}"
end

# True for a certificate CI made and can no longer use.
def leftover?(certificate)
  a = certificate.fetch("attributes", {})
  TYPES.include?(a["certificateType"]) && [a["name"], a["displayName"]].any? { |n| n.to_s.include?(MARK) }
end

def call(method, path, jwt)
  uri = URI(path.start_with?("http") ? path : API + path)
  request = method.new(uri)
  request["Authorization"] = "Bearer #{jwt}"
  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true) { |http| http.request(request) }
  raise "#{method::METHOD} #{uri.path}: HTTP #{response.code} #{response.body.to_s[0, 300]}" unless response.is_a?(Net::HTTPSuccess)
  response.body.to_s.empty? ? {} : JSON.parse(response.body)
end

if $PROGRAM_NAME == __FILE__
  jwt = token(ENV.fetch("ASC_KEY_ID"), ENV.fetch("ASC_ISSUER_ID"), ENV.fetch("ASC_KEY_P8"))
  certificates = []
  page = "/v1/certificates?limit=200"
  while page
    body = call(Net::HTTP::Get, page, jwt)
    certificates += body.fetch("data", [])
    page = body.dig("links", "next")
  end

  revoked = 0
  certificates.each do |certificate|
    a = certificate.fetch("attributes", {})
    line = "#{a["certificateType"]} | #{a["name"]} | expires #{a["expirationDate"]}"
    unless leftover?(certificate)
      puts "keep    #{line}"
      next
    end
    call(Net::HTTP::Delete, "/v1/certificates/#{certificate["id"]}", jwt)
    revoked += 1
    puts "revoked #{line}"
  end
  puts "#{revoked} of #{certificates.length} certificates revoked."
end
