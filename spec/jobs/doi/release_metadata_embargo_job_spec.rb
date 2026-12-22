require "rails_helper"

RSpec.describe Doi::ReleaseMetadataEmbargoJob do
  include ActiveJob::TestHelper

  let(:dataset) do
    create(:dataset, :published, embargo: Dataset::EMBARGO_METADATA, release_date: Date.current,
           identifier: "10.5072/example")
  end
  let(:service) { instance_double(Doi::SuppressionService, unsuppress_metadata: true) }

  before do
    allow(Doi::SuppressionService).to receive(:new).and_return(service)
  end

  it "restores metadata after the release date" do
    described_class.perform_now(dataset.id)
    expect(service).to have_received(:unsuppress_metadata)
  end

  it "does not expose metadata while suppression is active" do
    dataset.update!(hold_state: Dataset::HOLD_TEMP_METADATA)
    described_class.perform_now(dataset.id)
    expect(service).not_to have_received(:unsuppress_metadata)
  end

  it "reschedules when the embargo has been extended" do
    dataset.update!(release_date: Date.current + 5.days)
    expect { described_class.perform_now(dataset.id) }.to have_enqueued_job(described_class).with(dataset.id)
    expect(service).not_to have_received(:unsuppress_metadata)
  end

  it "raises when DataCite restoration fails so the job can retry" do
    allow(service).to receive(:unsuppress_metadata).and_return(false)
    expect { described_class.new.perform(dataset.id) }.to raise_error(/DataCite metadata release failed/)
  end

  it "does not enqueue jobs for datasets without a metadata embargo" do
    dataset.update!(embargo: Dataset::EMBARGO_NONE)
    expect { described_class.schedule_for(dataset: dataset) }.not_to have_enqueued_job(described_class)
  end
end