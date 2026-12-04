require "rails_helper"

RSpec.describe CloudConnection do
  it "encrypts credentials and persists rotated Box refresh tokens" do
    connection = described_class.create!(dataset: create(:dataset), user: create(:user),
      provider: "box", expires_at: 1.day.from_now)
    connection.store_tokens!("access_token" => "old-access", "refresh_token" => "old-refresh", "expires_at" => 1.minute.from_now.to_i)
    expect(connection.encrypted_credentials).not_to include("old-access", "old-refresh")
    expect(BoxStorage::Client).to receive(:token_request).with(grant_type: "refresh_token", refresh_token: "old-refresh")
      .and_return("access_token" => "new-access", "refresh_token" => "new-refresh", "expires_in" => 3600)
    expect(connection.access_token(force_refresh: true)).to eq("new-access")
    expect(connection.reload.access_token).to eq("new-access")
    expect(connection.encrypted_credentials).not_to include("new-refresh")
  end
end
