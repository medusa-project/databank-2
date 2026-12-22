require "rails_helper"

RSpec.describe CloudImports do
  it "reads symbol-keyed provider credentials and ignores the optional Box enterprise ID" do
    credentials = ActiveSupport::EncryptedConfiguration.new(
      config_path: "unused", key_path: "unused", env_key: "UNUSED_KEY", raise_if_missing_key: false
    )
    allow(credentials).to receive(:read).and_return(<<~YAML)
      :google:
        :client_id: google-client
        client_secret: google-secret
        api_key: picker-key
        project_number: 123456789
      :box:
        client_id: box-client
        :client_secret: box-secret
        enterprise_id: unused-enterprise
    YAML
    allow(Rails.application).to receive(:credentials).and_return(credentials)
    expect(GoogleDrive::Client.settings[:client_id]).to eq("google-client")
    expect(BoxStorage::Client.settings[:client_secret]).to eq("box-secret")
    expect { GoogleDrive::Client.ensure_configured! }.not_to raise_error
    expect { BoxStorage::Client.ensure_configured! }.not_to raise_error
  end

  describe ".ensure_importable!" do
    let(:dataset) { build(:dataset) }
    let(:curator) { build(:user, role: "curator") }

    it "allows curators to import into drafts" do
      expect { described_class.ensure_importable!(dataset, curator, provider: "Box") }.not_to raise_error
    end

    it "rejects depositors even when they can edit the dataset" do
      depositor = build(:user, email: dataset.depositor_email)
      expect { described_class.ensure_importable!(dataset, depositor, provider: "Box") }
        .to raise_error(CloudImports::Error, /Only curators/)
    end

    it "rejects published datasets" do
      dataset.publication_state = :published
      expect { described_class.ensure_importable!(dataset, curator, provider: "Google Drive") }
        .to raise_error(CloudImports::Error, /draft/)
    end
  end

  describe ".part_bytes" do
    it "keeps a 150 GB transfer within the multipart part limit" do
      size = described_class::MAX_BYTES
      part_size = described_class.part_bytes(size)
      expect((size + part_size - 1) / part_size).to be <= described_class::TARGET_PARTS
      expect(part_size).to be >= described_class::CHUNK_BYTES
    end
  end
end
