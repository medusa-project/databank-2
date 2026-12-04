class CloudConnection < ApplicationRecord
  belongs_to :user
  belongs_to :dataset
  has_many :cloud_imports, dependent: :destroy
  self.filter_attributes += [ :encrypted_credentials ]
  validates :provider, inclusion: { in: %w[google_drive box] }

  def self.encryptor
    key = Rails.application.key_generator.generate_key("cloud-import-temporary-credentials-v1", 32)
    ActiveSupport::MessageEncryptor.new(key, cipher: "aes-256-gcm", serializer: JSON)
  end

  def store_tokens!(tokens)
    unless tokens["access_token"].present? && tokens["refresh_token"].present? && tokens["expires_at"].to_i > Time.current.to_i
      raise CloudImports::Error, "Authorization did not provide background access. Authorize again."
    end

    update!(encrypted_credentials: self.class.encryptor.encrypt_and_sign(tokens, purpose: provider))
  end

  def access_token(force_refresh: false)
    with_lock do
      if expires_at <= Time.current || encrypted_credentials.blank?
        raise CloudImports::Error, "Authorization expired. Authorize again."
      end
      tokens = decrypt_credentials
      if force_refresh || tokens.fetch("expires_at").to_i <= 60.seconds.from_now.to_i
        tokens = refresh_tokens(tokens)
        store_tokens!(tokens)
      end
      tokens.fetch("access_token")
    end
  rescue ActiveSupport::MessageEncryptor::InvalidMessage
    raise CloudImports::Error, "Stored authorization is unavailable. Authorize again."
  end

  def release_if_unused!
    with_lock do
      update!(encrypted_credentials: nil) unless cloud_imports.where(status: CloudImports::ACTIVE_STATUSES).exists?
    end
  end

  private

  def decrypt_credentials
    self.class.encryptor.decrypt_and_verify(encrypted_credentials, purpose: provider)
  end

  def refresh_tokens(tokens)
    if provider == "google_drive"
      client = GoogleDrive::Client.oauth_client(refresh_token: tokens.fetch("refresh_token"))
      GoogleDrive::Client.token_request(client)
      { "access_token" => client.access_token, "refresh_token" => client.refresh_token.presence || tokens.fetch("refresh_token"),
        "expires_at" => client.expires_at&.to_i }
    else
      result = BoxStorage::Client.token_request(grant_type: "refresh_token", refresh_token: tokens.fetch("refresh_token"))
      { "access_token" => result["access_token"], "refresh_token" => result["refresh_token"],
        "expires_at" => Time.current.to_i + result.fetch("expires_in").to_i }
    end
  end
end
