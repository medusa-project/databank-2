require "rails_helper"

RSpec.describe "External delivery replay", type: :request do
  include ActiveJob::TestHelper

  around do |example|
    OmniAuth.config.test_mode = true
    example.run
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:developer] = nil
  end

  let(:dataset) do
    Dataset.create!(
      key: "IDB-5888888",
      title: "Replay Dataset",
      description: "Replay testing",
      owner_uid: "owner-replay",
      depositor_name: "Owner Replay",
      depositor_email: "owner-replay@example.edu",
      publication_state: :published,
      published_at: Time.current,
      identifier: "10.5555/IDB-5888888"
    )
  end

  it "allows admin to replay failed ingest and globus attempts" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    ingest_key = "dataset.published:#{dataset.id}:k1"
    globus_key = "dataset.published:#{dataset.id}:k2"

    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :ingest,
      event_name: "dataset.published",
      status: :failed,
      attempt: 1,
      idempotency_key: ingest_key
    )
    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :globus,
      event_name: "dataset.published",
      status: :failed,
      attempt: 1,
      idempotency_key: globus_key
    )

    post replay_failed_deliveries_dataset_path(dataset)

    expect(response).to redirect_to(medusa_integration_dataset_path(dataset))

    ingest_jobs = enqueued_jobs.select { |job| job[:job] == Ingest::PublishDatasetEventJob }
    globus_jobs = enqueued_jobs.select { |job| job[:job] == Globus::SubmitDatasetTransferJob }

    expect(ingest_jobs.map { |job| job[:args] }).to include([ dataset.id, ingest_key ])
    expect(globus_jobs.map { |job| job[:args] }).to include([ dataset.id, globus_key ])
  end

  it "replays only selected integration failures" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    ingest_key = "dataset.published:#{dataset.id}:only-ingest"
    globus_key = "dataset.published:#{dataset.id}:only-globus"

    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :ingest,
      event_name: "dataset.published",
      status: :failed,
      attempt: 1,
      idempotency_key: ingest_key
    )
    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :globus,
      event_name: "dataset.published",
      status: :failed,
      attempt: 1,
      idempotency_key: globus_key
    )

    post replay_failed_deliveries_dataset_path(dataset), params: { integration: "ingest" }

    expect(response).to redirect_to(medusa_integration_dataset_path(dataset))

    ingest_jobs = enqueued_jobs.select { |job| job[:job] == Ingest::PublishDatasetEventJob }
    globus_jobs = enqueued_jobs.select { |job| job[:job] == Globus::SubmitDatasetTransferJob }

    expect(ingest_jobs.map { |job| job[:args] }).to include([ dataset.id, ingest_key ])
    expect(globus_jobs).to be_empty
  end

  it "preserves the original file and key when replaying a per-file ingest failure" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    datafile = create(:datafile, dataset: dataset, attach_binary: false)
    key = "dataset.published:#{dataset.id}:file-replay:datafile:#{datafile.id}"
    ExternalDeliveryAttempt.create!(
      dataset: dataset, integration: :ingest, event_name: "dataset.published",
      status: :failed, attempt: 1, idempotency_key: key,
      details: { datafile_id: datafile.id }
    )

    expect do
      post replay_failed_deliveries_dataset_path(dataset), params: { integration: "ingest" }
    end.to have_enqueued_job(Ingest::PublishDatasetEventJob).with(dataset.id, key, datafile.id)
  end

  it "blocks dataset-level replay for response-acknowledged ingest failures unless forced" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    ingest_key = "dataset.published:#{dataset.id}:acknowledged"
    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :ingest,
      event_name: "dataset.published",
      status: :failed,
      response_status: :succeeded,
      attempt: 1,
      idempotency_key: ingest_key
    )

    post replay_failed_deliveries_dataset_path(dataset), params: { integration: "ingest" }

    expect(response).to redirect_to(medusa_integration_dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("acknowledged ingest attempt(s) were blocked")
    ingest_jobs = enqueued_jobs.select { |job| job[:job] == Ingest::PublishDatasetEventJob }
    expect(ingest_jobs).to be_empty
  end

  it "allows forced dataset-level replay for response-acknowledged ingest failures" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    ingest_key = "dataset.published:#{dataset.id}:acknowledged-force"
    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :ingest,
      event_name: "dataset.published",
      status: :failed,
      response_status: :succeeded,
      attempt: 1,
      idempotency_key: ingest_key
    )

    post replay_failed_deliveries_dataset_path(dataset), params: { integration: "ingest", force_replay: true }

    expect(response).to redirect_to(medusa_integration_dataset_path(dataset))
    ingest_jobs = enqueued_jobs.select { |job| job[:job] == Ingest::PublishDatasetEventJob }
    expect(ingest_jobs.map { |job| job[:args] }).to include([ dataset.id, ingest_key ])
  end

  it "shows external delivery actions on the Medusa integration page for admins" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    ExternalDeliveryAttempt.create!(
      dataset: dataset,
      integration: :ingest,
      event_name: "dataset.published",
      status: :failed,
      attempt: 2,
      idempotency_key: "dataset.published:#{dataset.id}:panel",
      response_uuid: "medusa-response-123",
      error_message: "Publisher timeout"
    )

    get medusa_integration_dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Medusa Preservation Summary")
    expect(response.body).to include("Failed attempts:")
    expect(response.body).to include("Replay All Failed Deliveries")
    expect(response.body).to include("Force Replay All Failed Deliveries")
    expect(response.body).to include("Replay ingest Failures")
    expect(response.body).to include("Force Replay ingest Failures")
    expect(response.body).to include("medusa-response-123")
    expect(response.body).to include("Medusa and Globus delivery attempt history")
  end

  it "shows preserved state and hides send when no files await ingest" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    dataset.update!(all_medusa: true)
    dataset.datafiles.update_all(storage_root: "medusa")

    get medusa_integration_dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Preserved")
    expect(response.body).to include("No files are awaiting Medusa ingest.")
    expect(response.body).not_to include("Send Missing Files to Medusa")
  end

  it "shows orphaned responses on the dataset Medusa integration page without stale freshness text" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    IngestResponseEvent.create!(
      status: :unmatched,
      integration: "ingest",
      correlation_key: "dataset.published:#{dataset.id}:orphan-1",
      received_at: 3.hours.ago,
      payload: { status: "ok", pass_through: { dataset_id: dataset.id } },
      raw_payload: "{\"status\":\"ok\"}",
      error_message: "No matching delivery attempt"
    )

    get medusa_integration_dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Medusa Preservation Summary")
    expect(response.body).to include("Unresolved Orphaned Ingest Responses")
    expect(response.body).to include("No matching delivery attempt")
    expect(response.body).to include("Acknowledge")
    expect(response.body).not_to include("Latest Medusa response")
    expect(response.body).not_to include("stale")
  end

  it "queues ingest for missing files on a published dataset" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    datafile = create(:datafile, dataset: dataset, attach_binary: false, binary_name: "awaiting-ingest.csv", storage_root: nil)

    get medusa_integration_dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Awaiting Medusa Ingest")
    expect(response.body).to include(datafile.binary_name)
    expect(response.body).to include("Send Missing Files to Medusa")

    expect do
      post send_missing_to_medusa_dataset_path(dataset)
    end.to have_enqueued_job(Ingest::PublishDatasetEventJob).with(dataset.id)

    expect(response).to redirect_to(medusa_integration_dataset_path(dataset))
  end

  it "does not send ingest requests for a draft dataset" do
    clear_enqueued_jobs
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    draft = create(:dataset, publication_state: :draft)

    post send_missing_to_medusa_dataset_path(draft)

    expect(response).to redirect_to(medusa_integration_dataset_path(draft))
    follow_redirect!
    expect(response.body).to include("Medusa ingest can be sent only for published datasets")
    expect(enqueued_jobs).to be_empty
  end

  it "blocks depositor access to the Medusa integration page" do
    sign_in_as(email: "owner-replay@example.edu", name: "Owner Replay", role: "depositor")

    get medusa_integration_dataset_path(dataset)

    expect(response).to redirect_to(root_path)
  end

  it "blocks non-admin replay attempts" do
    sign_in_as(email: "owner-replay@example.edu", name: "Owner Replay", role: "depositor")

    post replay_failed_deliveries_dataset_path(dataset)

    expect(response).to redirect_to(root_path)
    follow_redirect!
    expect(response.body).to include("You are not authorized to perform this action.")
  end

  def sign_in_as(email:, name:, role:)
    OmniAuth.config.mock_auth[:developer] = OmniAuth::AuthHash.new(
      provider: "developer",
      uid: email,
      info: {
        email: email,
        name: name,
        nickname: email,
        role: role
      }
    )

    get "/auth/developer/callback"
    expect(response).to have_http_status(:redirect)
  end
end
