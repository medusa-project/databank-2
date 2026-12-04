require "rails_helper"
require_relative "../support/cloud_import_helpers"

RSpec.describe CloudImportCleanupJob do
  include GoogleDriveHelpers

  it "fails expired imports, removes staged data and clears credentials" do
    dataset = create(:dataset)
    user = create(:user, role: "curator")
    connection = CloudConnection.create!(dataset: dataset, user: user, provider: "google_drive", expires_at: 1.day.from_now)
    connection.store_tokens!("access_token" => "access", "refresh_token" => "refresh", "expires_at" => 1.hour.from_now.to_i)
    import = CloudImport.enqueue!(dataset: dataset, user: user, connection: connection, metadata: drive_metadata)
    connection.update!(expires_at: 1.minute.ago)
    Dir.mktmpdir("cloud-cleanup-test") do |dir|
      allow(StorageManager.instance).to receive(:tmpdir).and_return(dir)
      FileUtils.mkdir_p(File.dirname(import.staging_path))
      File.binwrite(import.staging_path, "partial")
      described_class.new.perform
      expect(import.reload.status).to eq("failed")
      expect(File.exist?(import.staging_path)).to be false
      expect(connection.reload.encrypted_credentials).to be_nil
    end
  end
end
