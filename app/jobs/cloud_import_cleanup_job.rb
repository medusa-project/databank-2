class CloudImportCleanupJob < ApplicationJob
  self.queue_adapter = :solid_queue unless Rails.env.test?
  queue_as :default

  def perform
    CloudConnection.where("expires_at <= ?", Time.current).find_each do |connection|
      connection.cloud_imports.where(status: CloudImports::ACTIVE_STATUSES).find_each do |import|
        expired = import.with_lock do
          next false unless import.active?
          import.update!(status: "failed", error_message: "The import authorization expired. Authorize again.")
          true
        end
        if expired
          import.abort_s3_upload!
          import.remove_staging_file!
        end
      end
      connection.cloud_imports.where(status: %w[failed cancelled]).where.not(s3_upload_id: nil).find_each(&:abort_s3_upload!)
      connection.update!(encrypted_credentials: nil)
    end
  end
end
