class CloudImport < ApplicationRecord
  belongs_to :user
  belongs_to :dataset
  belongs_to :cloud_connection
  belongs_to :datafile, optional: true

  validates :status, inclusion: { in: CloudImports::STATUSES }
  validates :provider, inclusion: { in: %w[google_drive box] }
  before_destroy :abort_s3_upload!
  before_destroy :remove_staging_file!

  def self.enqueue!(dataset:, user:, connection:, metadata:)
    provider = connection.provider
    client_class = provider == "google_drive" ? GoogleDrive::Client : BoxStorage::Client
    metadata = client_class.validate_metadata!(metadata)
    import = dataset.with_lock do
      CloudImports.ensure_importable!(dataset, user, provider: provider)
      if dataset.cloud_imports.where(provider: provider, status: CloudImports::ACTIVE_STATUSES).exists?
        raise CloudImports::Error, "An import from this provider is already in progress for this dataset."
      end
      unless connection.dataset_id == dataset.id && connection.user_id == user.id &&
          connection.expires_at > Time.current && connection.encrypted_credentials.present?
        raise CloudImports::Error, "Authorization is unavailable. Authorize again."
      end
      if dataset.datafiles.where(binary_name: metadata.fetch("name")).exists?
        raise CloudImports::Error, "A file with this name already exists in the dataset."
      end
      if provider == "box" && !StorageManager.instance.draft_root.is_a?(MedusaStorage::Root::S3)
        raise CloudImports::Error, "Box imports require S3-backed draft storage."
      end
      create!(dataset: dataset, user: user, cloud_connection: connection, provider: provider,
              source_metadata: metadata, storage_key: "cloud-imports/#{SecureRandom.uuid}/#{metadata.fetch('name')}")
    end
    unless CloudImportJob.perform_later(import.id)
      import.update!(status: "failed", error_message: "The import could not be queued.")
      connection.release_if_unused!
      raise CloudImports::Error, "The import could not be queued. Please try again."
    end
    import
  rescue ActiveJob::EnqueueError, SolidQueue::Job::EnqueueError => e
    Rails.logger.error("Cloud import enqueue failed: #{e.class}")
    import&.update!(status: "failed", error_message: "The import could not be queued.")
    connection.release_if_unused!
    raise CloudImports::Error, "The import could not be queued. Please try again."
  end

  def active?
    CloudImports::ACTIVE_STATUSES.include?(status)
  end

  def status_payload
    { id: id, name: source_metadata["name"], size: source_metadata["size"].to_i, status: status,
      bytes_downloaded: bytes_downloaded, error: error_message, datafile_id: datafile&.web_id }
  end

  def abort_s3_upload!
    return if s3_upload_id.blank?

    CloudImports::S3MultipartUpload.new(self, StorageManager.instance.draft_root, provider: provider_name).abort!
  end

  def staging_path
    File.join(StorageManager.instance.tmpdir.to_s, "cloud-imports", "#{id}.part")
  end

  def remove_staging_file!
    File.delete(staging_path) if File.file?(staging_path)
  end

  def provider_name
    provider == "box" ? "Box" : "Google Drive"
  end
end
