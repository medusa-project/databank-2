class User < ApplicationRecord
  ROLES = %w[depositor curator admin guest no_deposit].freeze

  validates :provider, presence: true
  validates :uid,      presence: true, uniqueness: { scope: :provider }
  validates :email,    presence: true, uniqueness: true
  validates :role,     inclusion: { in: ROLES }

  def self.from_omniauth(auth)
    return unless auth && auth[:uid]

    user = User.find_by(provider: auth["provider"], uid: auth["uid"])
    if user
      user.update_with_omniauth(auth)
    else
      user = User.create_with_omniauth(auth)
    end
    user
  end

  def self.guest
    new(role: "guest")
  end

  def admin?
    role == "admin" || config_admin?
  end

  def system_admin?
    admin_netids_str = IDB_CONFIG[:admin][:netids].to_s.strip
    return false if admin_netids_str.blank?

    admin_netids = admin_netids_str.split(",").map { |x| x.strip }
    admin_uids = admin_netids.map { |x| "#{x}@illinois.edu" }
    return true if admin_uids.include?(uid)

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

  def self.create_with_omniauth(auth)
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

  def self.user_role(auth)
    # TEMPORARY DEBUG
    Rails.logger.debug("Determining user role for auth: #{auth.inspect}")
    Rails.logger.debug("Admin UIDs: #{IDB_CONFIG[:admin].inspect}")
    Rails.logger.debug("Auth UID: #{auth["uid"]}")
    Rails.logger.debug("Auth Email: #{auth["info"]["email"]}")
    return "admin" if IDB_CONFIG[:admin].include?(auth["uid"])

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

  def config_admin?
    IDB_CONFIG[:admin].include?(uid)
  end

  def self.illinois_email_for(netid)
    normalized_netid = normalize_admin_identifier(netid)
    return "" if normalized_netid.blank?
    return normalized_netid if normalized_netid.include?("@")

    "#{normalized_netid}@illinois.edu"
  end
end
