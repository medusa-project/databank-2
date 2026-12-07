class User < ApplicationRecord
  ROLES = %w[depositor curator admin guest no_deposit].freeze

  validates :provider, presence: true
  validates :uid,      presence: true, uniqueness: { scope: :provider }
  validates :email,    presence: true, uniqueness: true
  validates :role,     inclusion: { in: ROLES }

  class << self
    # Cache the admin netids to avoid repeated config parsing
    def admin_netids
      @admin_netids ||= begin
        admin_netids_str = IDB_CONFIG[:admin][:netids].to_s.strip
        return [] if admin_netids_str.blank?

        admin_netids_str.split(",").map { |x| x.strip }
      end
    end

    def from_omniauth(auth)
      return unless auth && auth[:uid]

      # In auth response, the uid is just a netid for shibboleth users, and does not include email address
      # However, databank configures the uid to be eppn, which is the email address
      user = User.find_by(provider: auth["provider"], email: auth["info"]["email"])
      if user
        user.update_with_omniauth(auth)
      else
        user = User.create_with_omniauth(auth)
      end
      user
    end

    def guest
      new(role: "guest")
    end

    def create_with_omniauth(auth)
      auth["info"]["role"] = User.user_role(auth) if auth["provider"] == "shibboleth"
      create! do |user|
        user.provider = auth["provider"]
        user.uid = auth["uid"]
        user.email = auth["info"]["email"]
        user.username = auth["info"]["email"].split("@").first
        user.name = auth["info"]["name"]
        user.role = auth["info"]["role"].presence || "depositor"
      end
    end

    def user_role(auth)
      # TEMPORARY DEBUG
      Rails.logger.warn("Determining user role for auth: #{auth.inspect}")
      Rails.logger.warn("Admin netids: #{admin_netids.inspect}")
      Rails.logger.warn("Auth email: #{auth["info"]["email"]}")
      Rails.logger.warn("Auth UID: #{auth["uid"]}")
      return "admin" if admin_netids.include?(auth["info"]["email"].split("@").first)

      return "curator" if ManagedCurator.exists?(email: auth["info"]["email"].strip.downcase)

      affiliations = auth.dig("extra", "raw_info", "iTrustAffiliation")
      return "no_deposit" unless affiliations.respond_to?(:split)

      affiliation_list = affiliations.split(";")
      return "depositor" if affiliation_list.include?("staff")

      if affiliation_list.include?("student")
        level_code = auth.dig("extra", "raw_info", "uiucEduStudentLevelCode")
        return level_code == "1U" ? "no_deposit" : "depositor"
      end

      "no_deposit"
    rescue StandardError
      "no_deposit"
    end

    def illinois_email_for(netid)
      normalized_netid = normalize_admin_identifier(netid)
      return "" if normalized_netid.blank?
      return normalized_netid if normalized_netid.include?("@")

      "#{normalized_netid}@illinois.edu"
    end
  end

  def admin?
    role == "admin" || config_admin?
  end

  def system_admin?
    # for User records, uid is formatted as an email address
    return true if admin_netids.include?(uid.split("@").first)

    # In development/test only: allow users with the admin role (via role switcher)
    # to be treated as system admins for testing. In demo/production, system admin
    # status is ONLY determined by the configured admin netids list.
    allow_role_based_admin = Rails.env.development? || Rails.env.test?
    admin? && allow_role_based_admin
  end

  def curator?
    return true if admin? || role == "curator"
    return false if email.blank?

    CuratorDirectory.includes_email?(email)
  end

  def depositor?
    return true if role == "depositor"
    return false if email.blank?

    ManagedDepositException.exists?(email: email.strip.downcase)
  end

  def update_with_omniauth(auth)
    auth["info"]["role"] = User.user_role(auth) if auth["provider"] == "shibboleth"
    update_attribute(:provider, auth["provider"]) # rubocop:disable Rails/SkipsModelValidations
    update_attribute(:uid, auth["uid"]) # rubocop:disable Rails/SkipsModelValidations
    update_attribute(:email, auth["info"]["email"]) # rubocop:disable Rails/SkipsModelValidations
    update_attribute(:username, email.split("@").first) # rubocop:disable Rails/SkipsModelValidations
    update_attribute(:name, auth["info"]["name"]) # rubocop:disable Rails/SkipsModelValidations
    update_attribute(:role, auth["info"]["role"].presence || role || "depositor") # rubocop:disable Rails/SkipsModelValidations
    self
  end

  def config_admin?
    IDB_CONFIG[:admin].include?(uid)
  end
end
