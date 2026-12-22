require "rails_helper"
require_relative "../support/cloud_import_helpers"
require "tmpdir"

RSpec.describe CloudImportJob do
  include GoogleDriveHelpers
  include BoxHelpers

  let(:dataset) { create(:dataset) }
  let(:user) { create(:user, role: "curator") }
  let(:connection) do
    CloudConnection.create!(dataset: dataset, user: user, provider: "google_drive", expires_at: 1.day.from_now).tap do |record|
      record.store_tokens!("access_token" => "access", "refresh_token" => "refresh", "expires_at" => 1.hour.from_now.to_i)
    end
  end
  let(:import) { CloudImport.enqueue!(dataset: dataset, user: user, connection: connection, metadata: drive_metadata) }
  let(:client) { instance_double(GoogleDrive::Client) }

  before do
    allow(GoogleDrive::Client).to receive(:new).and_return(client)
    allow(client).to receive(:metadata).and_return(drive_metadata)
    allow(client).to receive(:chunk).and_return("hello")
  end

  it "marks an import failed and clears credentials if the durable queue rejects it" do
    allow(CloudImportJob).to receive(:perform_later).and_raise(SolidQueue::Job::EnqueueError)
    expect { import }.to raise_error(CloudImports::Error, /could not be queued/)
    expect(dataset.cloud_imports.last.status).to eq("failed")
    expect(connection.reload.encrypted_credentials).to be_nil
  end

  it "copies a verified Drive file to filesystem draft storage and erases credentials" do
    Dir.mktmpdir("cloud-import-test") do |dir|
      root = MedusaStorage::Root::Filesystem.new(name: "draft", path: dir)
      allow(StorageManager.instance).to receive_messages(draft_root: root, tmpdir: dir)
      described_class.new.perform(import.id)

      expect(import.reload.status).to eq("complete")
      expect(import.datafile).to have_attributes(binary_name: "sample.csv", binary_size: 5, storage_root: "draft")
      root.with_input_io(import.storage_key) { |io| expect(io.read).to eq("hello") }
      expect(connection.reload.encrypted_credentials).to be_nil
    end
  end

  it "fails without creating a datafile when the source changes" do
    import
    allow(client).to receive(:metadata).and_return(drive_metadata.merge("version" => "changed"))
    described_class.new.perform(import.id)
    expect(import.reload.status).to eq("failed")
    expect(import.error_message).to include("changed")
    expect(dataset.datafiles).to be_empty
    expect(connection.reload.encrypted_credentials).to be_nil
  end

  it "resumes a staged Drive download from the last persisted offset" do
    Dir.mktmpdir("cloud-import-test") do |dir|
      root = MedusaStorage::Root::Filesystem.new(name: "draft", path: dir)
      allow(StorageManager.instance).to receive_messages(draft_root: root, tmpdir: dir)
      FileUtils.mkdir_p(File.dirname(import.staging_path))
      File.binwrite(import.staging_path, "hel")
      import.update!(bytes_downloaded: 3)
      expect(client).to receive(:chunk).with(drive_metadata, 3).and_return("lo")
      described_class.new.perform(import.id)
      expect(import.reload.status).to eq("complete")
      root.with_input_io(import.storage_key) { |io| expect(io.read).to eq("hello") }
      expect(File.exist?(import.staging_path)).to be false
    end
  end

  it "stops if the dataset is no longer a draft" do
    import
    dataset.update!(publication_state: :published)
    described_class.new.perform(import.id)
    expect(import.reload.status).to eq("failed")
    expect(dataset.datafiles).to be_empty
  end

  it "streams and verifies a Box file through S3 multipart upload" do
    s3 = Aws::S3::Client.new(region: "us-east-1", stub_responses: true, credentials: Aws::Credentials.new("test", "test"))
    root = MedusaStorage::Root::S3.new(name: "draft", bucket: "test", region: "us-east-1", prefix: "draft/")
    root.s3_client = s3
    allow(StorageManager.instance).to receive(:draft_root).and_return(root)
    box_connection = CloudConnection.create!(dataset: dataset, user: user, provider: "box", expires_at: 1.day.from_now)
    box_connection.store_tokens!("access_token" => "access", "refresh_token" => "refresh", "expires_at" => 1.hour.from_now.to_i)
    box_import = CloudImport.enqueue!(dataset: dataset, user: user, connection: box_connection, metadata: box_metadata)
    box_client = instance_double(BoxStorage::Client, metadata: box_metadata, chunk: "hello")
    allow(BoxStorage::Client).to receive(:new).and_return(box_client)
    etag = %("#{Digest::MD5.hexdigest(Digest::MD5.digest('hello'))}-1")
    head = { content_length: 5, metadata: { "box-import-id" => box_import.id.to_s }, etag: etag }
    s3.stub_responses(:head_object, [ "NotFound", head, head ])
    s3.stub_responses(:create_multipart_upload, upload_id: "upload")
    s3.stub_responses(:upload_part, etag: '"part"')

    described_class.new.perform(box_import.id)
    expect(box_import.reload.status).to eq("complete")
    expect(box_import.datafile).to have_attributes(binary_name: "sample.csv", binary_size: 5)
    expect(s3.api_requests.map { |request| request[:operation_name] }).to include(:upload_part, :complete_multipart_upload)
    expect(box_connection.reload.encrypted_credentials).to be_nil
  end
end
