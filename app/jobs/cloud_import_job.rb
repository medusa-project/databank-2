require "digest"
require "fileutils"
require "base64"

class CloudImportJob < ApplicationJob
  self.queue_adapter = :solid_queue unless Rails.env.test?
  queue_as :default

  retry_on StandardError, wait: :polynomially_longer, attempts: 3 do |job, error|
    job.send(:fail_import, "The import failed after repeated attempts. Start a new import.")
    Rails.logger.error("Cloud import #{job.arguments.first} exhausted retries: #{error.class}")
  end

  retry_on GoogleDrive::RetryableError, BoxStorage::RetryableError, CloudImports::RetryableError,
           wait: :polynomially_longer, attempts: 3 do |job, error|
    job.send(:fail_import, "The import failed after repeated attempts. Start a new import.")
    Rails.logger.error("Cloud import #{job.arguments.first} exhausted retries: #{error.class}")
  end

  def perform(import_id)
    @import_id = import_id
    import = CloudImport.find_by(id: import_id)
    return unless import&.active?

    acquired = CloudImports::TransferSlot.synchronize { transfer(import) }
    unless acquired
      self.class.set(wait: 1.minute).perform_later(import_id)
    end
  rescue GoogleDrive::RetryableError, BoxStorage::RetryableError, CloudImports::RetryableError
    raise
  rescue CloudImports::Error => e
    Rails.logger.warn("Cloud import #{import_id} stopped: #{e.message}")
    fail_import(e.message)
  rescue ActiveRecord::RecordNotFound
    fail_import("The dataset, file, or requesting user was removed.")
  end

  private

  def transfer(import)
    ensure_active!(import)
    client = import.provider == "box" ? BoxStorage::Client.new(import.cloud_connection) : GoogleDrive::Client.new(import.cloud_connection)
    verify_source!(client, import)
    import.with_lock do
      raise CloudImports::Error, "The import was cancelled." unless import.active?
      import.update!(status: "importing", error_message: nil)
    end
    root = StorageManager.instance.draft_root
    if root.is_a?(MedusaStorage::Root::S3)
      CloudImports::S3MultipartUpload.new(import, root, provider: import.provider_name).upload!(client) do
        verify_source!(client, import)
        ensure_active!(import)
      end
      finalize!(import, root)
    else
      transfer_to_filesystem!(client, import, root)
    end
    import.cloud_connection.release_if_unused!
  end

  def transfer_to_filesystem!(client, import, root)
    FileUtils.mkdir_p(File.dirname(import.staging_path), mode: 0o700)
    File.open(import.staging_path, File::RDWR | File::CREAT | File::BINARY | File::NOFOLLOW, 0o600, binmode: true) do |file|
      raise CloudImports::RetryableError, "Another worker is handling this import." unless file.flock(File::LOCK_EX | File::LOCK_NB)
      size = import.source_metadata.fetch("size").to_i
      offset = [ file.size, import.bytes_downloaded, size ].min
      file.truncate(offset)
      ensure_staging_space!(File.dirname(import.staging_path), size - offset)
      digest = Digest::MD5.new
      file.rewind
      buffer = "".b
      digest.update(buffer) while file.read(1.megabyte, buffer)
      file.seek(offset)
      import.update!(bytes_downloaded: offset)
      while offset < size
        ensure_active!(import)
        chunk = client.chunk(import.source_metadata, offset)
        file.write(chunk)
        file.flush
        file.fsync
        digest.update(chunk)
        offset += chunk.bytesize
        import.update!(bytes_downloaded: offset)
      end
      expected = import.source_metadata["md5Checksum"]
      if expected.present? && !digest.hexdigest.casecmp?(expected)
        raise CloudImports::Error, "The downloaded file failed its checksum check."
      end
      verify_source!(client, import)
      ensure_active!(import)
      file.rewind
      checksum = expected.present? ? Base64.strict_encode64([ expected ].pack("H*")) : nil
      root.copy_io_to(import.storage_key, file, checksum, size)
      finalize!(import, root)
    end
    import.remove_staging_file!
  ensure
    if root && import && !CloudImport.where(id: import.id, status: "complete").exists? && root.exist?(import.storage_key)
      root.delete_content(import.storage_key)
    end
  end

  def ensure_staging_space!(directory, remaining)
    output = IO.popen([ "df", "-Pk", directory ], err: File::NULL, &:read)
    raise CloudImports::Error, "Could not check temporary disk space." unless $?.success?
    available = Integer(output.lines.last.split[3]) * 1024
    raise CloudImports::Error, "Insufficient temporary disk space for this import." if available < remaining + 10_000_000_000
  end

  def finalize!(import, root)
    import.dataset.with_lock do
      import.with_lock do
        ensure_active!(import)
        if import.dataset.datafiles.where(binary_name: import.source_metadata.fetch("name")).exists?
          raise CloudImports::Error, "A file with this name already exists in the dataset."
        end
        unless root.size(import.storage_key) == import.source_metadata.fetch("size").to_i
          raise CloudImports::Error, "The stored file size does not match the source file."
        end
        file = import.dataset.datafiles.create!(binary_name: import.source_metadata.fetch("name"),
          binary_size: import.source_metadata.fetch("size").to_i, storage_root: root.name, storage_key: import.storage_key)
        import.dataset.update!(all_globus: false, all_medusa: false) if import.dataset.all_globus? || import.dataset.all_medusa?
        import.update!(datafile: file, status: "complete", error_message: nil, s3_upload_id: nil, s3_uploaded_parts: [])
      end
    end
  end

  def verify_source!(client, import)
    client_class = import.provider == "box" ? BoxStorage::Client : GoogleDrive::Client
    current = client_class.validate_metadata!(client.metadata(import.source_metadata.fetch("id")))
    fields = import.provider == "box" ? %w[id name size version sha1] : %w[id name size version md5Checksum]
    unless current.slice(*fields) == import.source_metadata.slice(*fields)
      raise CloudImports::Error, "The source file changed. Select it again to import the current version."
    end
  end

  def ensure_active!(import)
    import.reload
    raise CloudImports::Error, "The import was cancelled." unless import.active?
    CloudImports.ensure_importable!(import.dataset.reload, import.user.reload, provider: import.provider_name)
    if import.cloud_connection.expires_at <= Time.current
      raise CloudImports::Error, "The import authorization expired. Authorize again."
    end
  end

  def fail_import(message)
    import = CloudImport.find_by(id: @import_id || arguments.first)
    return unless import
    changed = import.with_lock do
      next false unless import.active?
      import.update!(status: "failed", error_message: message)
      true
    end
    return unless changed
    import.abort_s3_upload!
    import.remove_staging_file!
    import.cloud_connection.release_if_unused!
  end
end
