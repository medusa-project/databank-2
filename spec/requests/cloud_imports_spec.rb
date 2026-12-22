require "rails_helper"
require_relative "../support/cloud_import_helpers"

RSpec.describe "Cloud imports", type: :request do
  include GoogleDriveHelpers
  include BoxHelpers

  let(:dataset) { create(:dataset) }
  let(:base) { "/datasets/#{dataset.key}/cloud/google_drive" }

  around do |example|
    OmniAuth.config.test_mode = true
    example.run
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:developer] = nil
  end

  def sign_in(role, email)
    OmniAuth.config.mock_auth[:developer] = OmniAuth::AuthHash.new(
      provider: "developer", uid: email, info: { email: email, name: "Test User", nickname: email, role: role }
    )
    get "/auth/developer/callback"
  end

  it "does not expose import controls or endpoints to a depositor" do
    sign_in("depositor", dataset.depositor_email)
    get edit_dataset_path(dataset)
    expect(response.body).not_to include("Import from Google Drive")
    post "#{base}/authorize"
    expect(response).to have_http_status(:forbidden)
  end

  it "shows both provider controls to curators" do
    sign_in("curator", "curator@example.edu")
    get edit_dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Import from Google Drive", "Import from Box")
  end

  it "rejects an OAuth callback without the session state" do
    sign_in("curator", "curator@example.edu")
    get "/integrations/google_drive/callback", params: { state: "fake", code: "fake" }
    expect(response).to have_http_status(:unprocessable_content)
    expect(CloudConnection.count).to eq(0)
  end

  it "authorizes, previews, and enqueues a selected Drive file" do
    sign_in("curator", "curator@example.edu")
    allow(GoogleDrive::Client).to receive(:settings).and_return(
      client_id: "client", client_secret: "secret", api_key: "key", project_number: "123"
    )
    post "#{base}/authorize"
    expect(response).to have_http_status(:ok)
    state = URI.decode_www_form(URI(response.parsed_body.fetch("authorization_url")).query).to_h.fetch("state")
    oauth = instance_double(Signet::OAuth2::Client, access_token: "access", refresh_token: "refresh", expires_at: 1.hour.from_now)
    allow(GoogleDrive::Client).to receive(:exchange_code).and_return(oauth)
    get "/integrations/google_drive/callback", params: { state: state, code: "test-code" }
    expect(response).to have_http_status(:ok)
    client = instance_double(GoogleDrive::Client, metadata: drive_metadata)
    allow(GoogleDrive::Client).to receive(:new).and_return(client)
    post "#{base}/preview", params: { file_id: "drive-file-123" }
    expect(response).to have_http_status(:ok)
    selection = response.parsed_body.fetch("selection_id")
    post "#{base}/imports", params: { selection_id: selection }
    expect(response).to have_http_status(:accepted)
    expect(response.parsed_body).to include("status" => "queued", "name" => "sample.csv")
    expect(CloudImportJob).to have_been_enqueued
    expect(dataset.datafiles).to be_empty
    post "#{base}/imports", params: { selection_id: selection }
    expect(response).to have_http_status(:unprocessable_content)
    delete "#{base}/imports/#{CloudImport.last.id}"
    expect(response.parsed_body.fetch("status")).to eq("cancelled")
    expect(CloudConnection.last.encrypted_credentials).to be_nil
  end

  it "authorizes Box and returns a downscoped picker token" do
    sign_in("curator", "curator@example.edu")
    root = MedusaStorage::Root::S3.new(name: "draft", bucket: "test", region: "us-east-1", prefix: "draft/")
    allow(StorageManager.instance).to receive(:draft_root).and_return(root)
    allow(BoxStorage::Client).to receive(:settings).and_return(client_id: "client", client_secret: "secret")
    box_base = "/datasets/#{dataset.key}/cloud/box"
    post "#{box_base}/authorize"
    expect(response).to have_http_status(:ok)
    state = URI.decode_www_form(URI(response.parsed_body.fetch("authorization_url")).query).to_h.fetch("state")
    allow(BoxStorage::Client).to receive(:token_request).and_return(
      { "access_token" => "access", "refresh_token" => "refresh", "expires_in" => 3600 },
      { "access_token" => "picker-only" }
    )
    get "/integrations/box/callback", params: { state: state, code: "test-code" }
    expect(response).to have_http_status(:ok)
    get "#{box_base}/picker"
    expect(response.parsed_body).to eq("access_token" => "picker-only")
    client = instance_double(BoxStorage::Client, metadata: box_metadata)
    allow(BoxStorage::Client).to receive(:new).and_return(client)
    post "#{box_base}/preview", params: { file_id: "12345" }
    expect(response).to have_http_status(:ok)
    post "#{box_base}/imports", params: { selection_id: response.parsed_body.fetch("selection_id") }
    expect(response).to have_http_status(:accepted)
    expect(CloudImport.last.provider).to eq("box")
  end
end
