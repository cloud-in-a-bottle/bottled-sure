# Cloud in a Bottle integration (bottled-sure packaging, not part of upstream Sure). bottle/Dockerfile sets
# BOTTLE_OWNER_SSO=true; nothing here changes anything when it is unset.
if ENV["BOTTLE_OWNER_SSO"] == "true"
  # The router keeps the owner's login in a cookie named `session_token` on the zone's parent domain, and Sure keeps
  # its own login in a cookie with the same name on the app's subdomain. Browsers send both, and the router would read
  # Sure's and refuse the request. So on the wire Sure's cookie is called `sure_session_token`: this renames it in
  # responses and back in requests, before anything in Rails sees the cookie header.
  class BottleSessionCookieRename
    APP_NAME = "session_token".freeze
    WIRE_NAME = "sure_session_token".freeze

    def initialize(app)
      @app = app
    end

    def call(env)
      if (cookie_header = env["HTTP_COOKIE"].presence)
        pairs = cookie_header.split(/;\s*/)
        # The router doesn't forward its own credential, but drop any `session_token` that does arrive so it can
        # never be mistaken for Sure's.
        pairs.reject! { |pair| pair.start_with?("#{APP_NAME}=") }
        pairs.map! { |pair| pair.start_with?("#{WIRE_NAME}=") ? APP_NAME + pair.delete_prefix(WIRE_NAME) : pair }
        env["HTTP_COOKIE"] = pairs.join("; ")
      end

      status, headers, body = @app.call(env)
      rename_set_cookie!(headers)
      [ status, headers, body ]
    end

    private
      def rename_set_cookie!(headers)
        key = headers.key?("set-cookie") ? "set-cookie" : ("Set-Cookie" if headers.key?("Set-Cookie"))
        return unless key

        value = headers[key]
        cookies = value.is_a?(Array) ? value : value.to_s.split("\n")
        cookies = cookies.map { |c| c.start_with?("#{APP_NAME}=") ? WIRE_NAME + c.delete_prefix(APP_NAME) : c }
        headers[key] = value.is_a?(Array) ? cookies : cookies.join("\n")
      end
  end

  Rails.application.config.middleware.insert_before 0, BottleSessionCookieRename

  # Owner sign-in: app/controllers/concerns/bottle_owner_sso.rb.
  Rails.application.config.to_prepare do
    ApplicationController.include(BottleOwnerSso) unless ApplicationController < BottleOwnerSso
  end
end
