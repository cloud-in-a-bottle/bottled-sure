# Cloud in a Bottle owner sign-in (bottled-sure packaging, not part of upstream Sure).
#
# The Cloud in a Bottle router authenticates the instance owner and stamps every request it forwards for them with
# `X-OpenHost-Is-Owner: true`. It drops any X-OpenHost-* header a client sends, so the header cannot be forged from
# outside. When it is present and the browser has no Sure session yet, this signs the owner in as the instance's
# first super admin, creating that user (and its family) on first visit. Sure's onboarding then asks for their name,
# currency and so on as usual.
#
# Only included when BOTTLE_OWNER_SSO=true (see config/initializers/bottle.rb), so upstream behaviour is
# unchanged everywhere else.
module BottleOwnerSso
  extend ActiveSupport::Concern

  OWNER_HEADER = "X-OpenHost-Is-Owner".freeze

  included do
    prepend_before_action :bottle_owner_sign_in
  end

  class_methods do
    # The user the owner is signed in as: the oldest active super admin, else the oldest active user, else a new
    # super admin in a new family.
    def bottle_owner_user!
      existing = bottle_existing_owner
      return existing if existing

      User.transaction do
        # Same lock registration takes, so two first requests cannot both create a "first" user.
        User.lock_first_user_role!
        bottle_existing_owner || User.create!(
          family: Family.new,
          email: bottle_owner_email,
          role: User.role_for_new_family_creator(fallback_role: :super_admin),
          # No local password: the router is the sign-in, like Sure's own SSO-provisioned users.
          skip_password_validation: true
        )
      end
    end

    def bottle_existing_owner
      active = User.where(active: true).order(:created_at)
      active.find_by(role: "super_admin") || active.first
    end

    # Only a starting point (the owner can change it in settings), so it just has to be a valid, unique address.
    def bottle_owner_email
      local = ENV.fetch("BOTTLE_OWNER_USERNAME", "owner").downcase.gsub(/[^a-z0-9._+-]/, "").delete_prefix(".").delete_suffix(".")
      local = "owner" if local.blank?
      # The zone domain can carry a port (eg a local test zone), which is not valid in an email address.
      domain = ENV["BOTTLE_ZONE_DOMAIN"].to_s.downcase.split(":").first.presence || "localhost"
      email = "#{local}@#{domain}"
      email.match?(URI::MailTo::EMAIL_REGEXP) ? email : "owner@localhost"
    end
  end

  private
    def bottle_owner_sign_in
      return unless request.headers[OWNER_HEADER] == "true"
      # The API authenticates with its own API keys and OAuth tokens, never the browser session.
      return if self.class.name.start_with?("Api::")
      return if Session.find_active_by_cookie(cookies.signed[:session_token])

      set_request_details
      return unless create_session_for(self.class.bottle_owner_user!)

      # Don't leave the owner on a sign-in or sign-up form they no longer need.
      redirect_to root_path if controller_name.in?(%w[sessions registrations]) && action_name == "new"
    end
end
