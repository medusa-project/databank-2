require "rails_helper"

RSpec.describe "Datasets workflow", type: :request do
  include ActiveJob::TestHelper

  around do |example|
    OmniAuth.config.test_mode = true
    ActionMailer::Base.deliveries.clear
    example.run
  ensure
    OmniAuth.config.test_mode = false
    OmniAuth.config.mock_auth[:developer] = nil
    ActionMailer::Base.deliveries.clear
  end

  it "schedules DataCite metadata release when publishing an embargoed dataset" do
    sign_in_as(email: "embargo-owner@example.edu", name: "Embargo Owner", role: "depositor")
    dataset = create(:dataset, :with_required_metadata, owner_uid: "embargo-owner@example.edu",
                     depositor_email: "embargo-owner@example.edu", embargo: Dataset::EMBARGO_METADATA,
                     release_date: Date.current + 10.days)

    expect { post publish_dataset_path(dataset) }
      .to have_enqueued_job(Doi::ReleaseMetadataEmbargoJob).with(dataset.id)
    expect(dataset.reload).to be_published
  end

  it "synchronizes published edits and reschedules an updated metadata embargo" do
    sign_in_as(email: "edit-owner@example.edu", name: "Edit Owner", role: "depositor")
    dataset = create(:dataset, :published, owner_uid: "edit-owner@example.edu", depositor_email: "edit-owner@example.edu",
                     identifier: "10.5072/example", embargo: Dataset::EMBARGO_METADATA, release_date: Date.current + 10.days)
    service = instance_double(Doi::IdentifierService, mint_for_publish!: dataset.identifier)
    allow(Doi::IdentifierService).to receive(:new).and_return(service)

    expect do
      patch dataset_path(dataset), params: { dataset: { title: "Updated title", release_date: (Date.current + 5.days).iso8601 } }
    end.to have_enqueued_job(Doi::ReleaseMetadataEmbargoJob).with(dataset.id)

    expect(response).to redirect_to(dataset_path(dataset))
    expect(service).to have_received(:mint_for_publish!).with(require_success: true)
  end

  it "warns when a published edit cannot be synchronized with DataCite" do
    sign_in_as(email: "sync-owner@example.edu", name: "Sync Owner", role: "depositor")
    dataset = create(:dataset, :published, owner_uid: "sync-owner@example.edu", depositor_email: "sync-owner@example.edu",
                     identifier: "10.5072/example")
    service = instance_double(Doi::IdentifierService)
    allow(Doi::IdentifierService).to receive(:new).and_return(service)
    allow(service).to receive(:mint_for_publish!).and_raise(Net::OpenTimeout, "timeout")

    patch dataset_path(dataset), params: { dataset: { title: "Updated title" } }

    expect(dataset.reload.title).to eq("Updated title")
    expect(response).to redirect_to(dataset_path(dataset))
    expect(flash[:alert]).to include("DataCite was not updated")
  end

  it "allows a depositor to create edit and publish a dataset with contact creator" do
    clear_enqueued_jobs
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Draft Dataset",
        description: "Initial description",
        keywords: "climate;temperature",
        subject: "Environmental Science",
        license: "CC-BY-4.0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    expect(response).to redirect_to(dataset_path(dataset))

    follow_redirect!
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Draft Dataset")

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Updated Dataset",
        description: "Updated description",
        keywords: "climate;temperature;time-series",
        subject: "Earth Systems",
        license: "CC0",
        publisher: "University Library"
      }
    }
    expect(response).to redirect_to(dataset_path(dataset))

    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Researcher One",
        email: "researcher@example.edu",
        contact: true,
        position: 1
      }
    }
    expect(response).to redirect_to(edit_dataset_path(dataset))

    csv_fixture = Rails.root.join("test/fixtures/files/analysis.csv")
    uploaded_file = Rack::Test::UploadedFile.new(csv_fixture, "text/csv")

    post dataset_datafiles_path(dataset), params: {
      datafile: {
        binary: uploaded_file,
        description: "Primary analysis file"
      }
    }
    expect(response).to redirect_to(edit_dataset_path(dataset))

    datafile = dataset.datafiles.order(:created_at).last
    expect(datafile.binary).to be_attached
    expect(datafile.binary_name).to eq("analysis.csv")

    get download_dataset_datafile_path(dataset, datafile)
    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include('attachment; filename="analysis.csv"')
    expect(response.body).to include("column_a,column_b")

    post publish_dataset_path(dataset)

    ingest_jobs = enqueued_jobs.select { |job| job[:job] == Ingest::PublishDatasetEventJob }
    globus_jobs = enqueued_jobs.select { |job| job[:job] == Globus::SubmitDatasetTransferJob }

    expect(ingest_jobs.map { |job| job[:args].first }).to include(dataset.id)
    expect(globus_jobs.map { |job| job[:args].first }).to include(dataset.id)
    expect(response).to redirect_to(dataset_path(dataset))

    dataset.reload
    expect(dataset).to be_published
    expect(dataset.title).to eq("Updated Dataset")
    expect(dataset.keywords).to eq("climate;temperature;time-series")
    expect(dataset.subject).to eq("Earth Systems")
    expect(dataset.license).to eq("CC0")
    expect(dataset.publisher).to eq("University Library")
    expect(dataset.identifier).to eq("10.5555/#{dataset.key}")
  end

  it "accepts nested metadata attributes in a single dataset create request" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Atomic Nested Dataset",
        description: "Created with nested payload",
        keywords: "nested,atomic",
        subject: "Data Management",
        license: "CC0",
        publisher: "Illinois Data Bank",
        have_permission: "yes",
        removed_private: "yes",
        agree: "yes",
        org_creators: false,
        creators_attributes: [
          {
            given_name: "Alex",
            family_name: "Researcher",
            email: "alex@example.edu",
            is_contact: true,
            row_position: 1
          }
        ],
        funders_attributes: [
          {
            name: "U.S. Department of Energy (DOE)",
            identifier: "10.13039/100000015",
            grant: "DE-55555",
            row_position: 1
          }
        ],
        related_materials_attributes: [
          {
            material_type: "Journal Article",
            citation: "Research Group (2026) Companion article",
            uri: "https://example.org/article",
            relation_type: "IsSupplementTo",
            row_position: 1
          }
        ]
      }
    }

    dataset = Dataset.order(:created_at).last

    expect(response).to redirect_to(dataset_path(dataset))
    expect(dataset.have_permission).to eq("yes")
    expect(dataset.removed_private).to eq("yes")
    expect(dataset.agree).to eq("yes")
    expect(dataset.creators.count).to eq(1)
    expect(dataset.funders.count).to eq(1)
    expect(dataset.related_materials.count).to eq(1)
    expect(dataset.corresponding_creator_name).to eq("Alex Researcher")
    expect(dataset.corresponding_creator_email).to eq("alex@example.edu")
    expect(dataset.creators.first.row_position).to eq(1)
    expect(dataset.funders.first.grant).to eq("DE-55555")
    expect(dataset.funders.first.award_number).to eq("DE-55555")
    expect(dataset.related_materials.first.title).to eq("Research Group (2026) Companion article")
  end

  it "hides preview action when no preview is available" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Preview Visibility Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    previewable_file = create(:datafile, dataset: dataset)
    unavailable_preview_file = create(
      :datafile,
      dataset: dataset,
      attach_binary: false,
      binary_name: "raw.bin",
      binary_size: 128,
      storage_root: nil,
      storage_key: nil,
      peek_type: Datafile::PeekType::NONE,
      peek_content: nil
    )

    get dataset_path(dataset)

    expect(response).to have_http_status(:ok)

    previewable_path = view_dataset_datafile_path(dataset, previewable_file)
    unavailable_path = view_dataset_datafile_path(dataset, unavailable_preview_file)
    expect(response.body).to include(previewable_path)
    expect(response.body).not_to include(unavailable_path)
  end

  it "destroys individual creators when switching to organization creator mode" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Creator Mode Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Creator Mode Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        org_creators: true,
        creators_attributes: [
          {
            given_name: "Ada",
            family_name: "Lovelace",
            email: "ada@example.edu",
            row_position: 1,
            is_contact: true
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Creator Mode Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        org_creators: true
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    dataset.reload
    expect(dataset.org_creators).to be(true)
    expect(dataset.creators.count).to eq(0)
    expect(dataset.contributors.count).to eq(0)
  end

  it "destroys organization creators when switching to individual creator mode" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Creator Mode Roundtrip Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Creator Mode Roundtrip Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        org_creators: true,
        creators_attributes: [
          {
            institution_name: "Center for Legacy Parity",
            email: "legacy@example.edu",
            type_of: Dataset::CREATOR_TYPE_INSTITUTION,
            row_position: 1,
            is_contact: true
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    dataset.reload
    expect(dataset.org_creators).to be(true)
    expect(dataset.creators.count).to eq(1)
    expect(dataset.creators.first.type_of).to eq(Dataset::CREATOR_TYPE_INSTITUTION)

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Creator Mode Roundtrip Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        org_creators: false
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    dataset.reload
    expect(dataset.org_creators).to be(false)
    expect(dataset.creators.count).to eq(0)
  end

  it "renders distinct creator form elements for individual vs organization mode" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "admin")

    post datasets_path, params: {
      dataset: {
        title: "Creator Mode UI Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    get edit_dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Family Name(s)")
    expect(response.body).to include("Given Name(s)")
    expect(response.body).to include("ORCID")
    expect(response.body).not_to include("Organization Name(s)")

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Creator Mode UI Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        org_creators: true
      }
    }

    get edit_dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Organization Name(s)")
    expect(response.body).not_to include("Family Name(s)")
    expect(response.body).not_to include("Given Name(s)")
  end

  it "persists row positions from nested metadata updates" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Row Position Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Row Position Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        creators_attributes: [
          { given_name: "First", family_name: "Creator", row_position: 2 },
          { given_name: "Second", family_name: "Creator", row_position: 1 }
        ],
        funders_attributes: [
          { name: "Funder One", row_position: 2 },
          { name: "Funder Two", row_position: 1 }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    dataset.reload
    expect(dataset.creators.map(&:row_position)).to eq([ 1, 2 ])
    expect(dataset.creators.map(&:given_name)).to eq([ "Second", "First" ])
    expect(dataset.funders.map(&:row_position)).to eq([ 1, 2 ])
    expect(dataset.funders.map(&:name)).to eq([ "Funder Two", "Funder One" ])
  end

  it "persists ordering from position-only nested metadata updates" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Position Only Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Position Only Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        contributors_attributes: [
          { name: "Contributor One", role: "Analyst", position: 2 },
          { name: "Contributor Two", role: "Analyst", position: 1 }
        ],
        related_materials_attributes: [
          { title: "Material One", link: "https://example.org/material-1", position: 2 },
          { title: "Material Two", link: "https://example.org/material-2", position: 1 }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    dataset.reload
    expect(dataset.contributors.map(&:row_position)).to eq([ 1, 2 ])
    expect(dataset.contributors.map(&:name)).to eq([ "Contributor Two", "Contributor One" ])
    expect(dataset.related_materials.map(&:row_position)).to eq([ 1, 2 ])
    expect(dataset.related_materials.map(&:title)).to eq([ "Material Two", "Material One" ])
  end

  it "returns ORCID lookup results for dataset creators" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "ORCID Lookup Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    payload = {
      "expanded-result" => [
        {
          "orcid-id" => "0000-0002-1825-0097",
          "family-names" => "Lovelace",
          "given-names" => "Ada",
          "institution-name" => "Analytical Engine Institute"
        }
      ]
    }.to_json

    response_double = instance_double("Net::HTTPResponse", body: payload)
    allow(response_double).to receive(:is_a?).with(Net::HTTPSuccess).and_return(true)
    allow(Net::HTTP).to receive(:start).and_return(response_double)

    get orcid_lookup_dataset_creators_path(dataset), params: { family_name: "Lovelace", given_name: "Ada" }

    expect(response).to have_http_status(:ok)
    body = JSON.parse(response.body)
    expect(body["results"]).to be_an(Array)
    expect(body["results"].first["orcid"]).to eq("0000-0002-1825-0097")
  end

  it "downloads using medusa storage metadata without attachment" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Storage-backed Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    datafile = dataset.datafiles.create!(
      web_id: "m3d55",
      binary_name: "remote.csv",
      binary_size: 14,
      storage_root: "medusa",
      storage_key: "path/to/remote.csv"
    )

    allow_any_instance_of(Datafile).to receive(:exists_on_storage?).and_return(true)
    allow_any_instance_of(Datafile).to receive(:with_input_io).and_yield(StringIO.new("a,b\n1,2\n"))

    get download_dataset_datafile_path(dataset, datafile)

    expect(response).to have_http_status(:ok)
    expect(response.headers["Content-Disposition"]).to include('attachment; filename="remote.csv"')
    expect(response.body).to include("a,b")
  end

  it "shows the shared legacy funder catalog on the edit form" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Catalog Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    get edit_dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("known-funders")
    expect(response.body).to include("U.S. Dept. of Energy (DOE)")
    expect(response.body).to include("value=\"DOE\"")
    expect(response.body).not_to include("<h2 class='idb-section-title'>Contributors</h2>")
  end

  it "keeps only one primary contact creator at a time" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Creator Contact Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator One",
        email: "one@example.edu",
        contact: true,
        position: 1
      }
    }
    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator Two",
        email: "two@example.edu",
        contact: false,
        position: 2
      }
    }

    second_creator = dataset.creators.find_by!(name: "Creator Two")

    patch dataset_creator_path(dataset, second_creator), params: {
      creator: {
        name: "Creator Two",
        email: "two@example.edu",
        contact: true,
        position: 2
      }
    }

    expect(response).to redirect_to(edit_dataset_path(dataset))
    expect(dataset.creators.find_by!(name: "Creator One").reload.contact).to be(false)
    expect(second_creator.reload.contact).to be(true)
  end

  it "keeps only one contact creator when updated through nested dataset attributes" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Nested Contact Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    first_creator = dataset.creators.create!(
      name: "Creator One",
      email: "one@example.edu",
      is_contact: true,
      row_position: 1
    )
    second_creator = dataset.creators.create!(
      name: "Creator Two",
      email: "two@example.edu",
      is_contact: false,
      row_position: 2
    )

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Nested Contact Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        creators_attributes: [
          {
            id: first_creator.id,
            name: "Creator One",
            email: "one@example.edu",
            is_contact: false,
            row_position: 1
          },
          {
            id: second_creator.id,
            name: "Creator Two",
            email: "two@example.edu",
            is_contact: true,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))

    dataset.reload
    expect(dataset.creators.count).to eq(2)
    expect(first_creator.reload.contact).to be(false)
    expect(first_creator.reload.is_contact).to be(false)
    expect(second_creator.reload.contact).to be(true)
    expect(second_creator.reload.is_contact).to be(true)
    expect(dataset.corresponding_creator_name).to eq("Creator Two")
    expect(dataset.corresponding_creator_email).to eq("two@example.edu")
  end

  it "clears corresponding creator fields when nested updates remove all creator contacts" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Nested Contact Clear Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    first_creator = dataset.creators.create!(
      name: "Creator One",
      email: "one@example.edu",
      is_contact: true,
      row_position: 1
    )
    second_creator = dataset.creators.create!(
      name: "Creator Two",
      email: "two@example.edu",
      is_contact: false,
      row_position: 2
    )
    dataset.reload

    expect(dataset.corresponding_creator_name).to eq("Creator One")
    expect(dataset.corresponding_creator_email).to eq("one@example.edu")

    patch dataset_path(dataset), params: {
      dataset: {
        title: "Nested Contact Clear Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank",
        creators_attributes: [
          {
            id: first_creator.id,
            name: "Creator One",
            email: "one@example.edu",
            is_contact: false,
            row_position: 1
          },
          {
            id: second_creator.id,
            name: "Creator Two",
            email: "two@example.edu",
            is_contact: false,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))

    dataset.reload
    expect(first_creator.reload.contact).to be(false)
    expect(first_creator.reload.is_contact).to be(false)
    expect(second_creator.reload.contact).to be(false)
    expect(second_creator.reload.is_contact).to be(false)
    expect(dataset.corresponding_creator_name).to be_nil
    expect(dataset.corresponding_creator_email).to be_nil
  end

  it "saves a draft without a primary contact but blocks publication" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: { dataset: { title: "Draft without primary contact" } }
    dataset = Dataset.order(:created_at).last
    post dataset_datafiles_path(dataset), params: {
      datafile: {
        binary: Rack::Test::UploadedFile.new(Rails.root.join("test/fixtures/files/analysis.csv"), "text/csv")
      }
    }

    patch dataset_path(dataset), params: {
      dataset: {
        creators_attributes: {
          "0" => { name: "Draft Author", email: "author@example.edu", contact: false, is_contact: false, position: 1 }
        }
      }
    }

    expect(response).to redirect_to(dataset_path(dataset))
    expect(dataset.reload).to be_draft
    expect(dataset.creators.count).to eq(1)
    expect(dataset.creators.none?(&:contact_selected?)).to be(true)
    expect(dataset.missing_publish_fields).to eq([ "contact creator" ])

    post publish_dataset_path(dataset)

    expect(response).to redirect_to(dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Cannot publish: contact creator required.")
    expect(dataset.reload).to be_draft
  end

  it "blocks publish until every creator has an email address" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Creator Email Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator One",
        email: "one@example.edu",
        contact: true,
        position: 1
      }
    }
    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator Two",
        email: "",
        contact: false,
        position: 2
      }
    }
    expect(response).to have_http_status(:redirect)
    expect(dataset.creators.find_by!(name: "Creator Two").email).to be_blank

    patch dataset_path(dataset), params: { dataset: { title: "Updated draft with missing creator email" } }
    expect(response).to redirect_to(dataset_path(dataset))
    expect(dataset.reload.title).to eq("Updated draft with missing creator email")

    csv_fixture = Rails.root.join("test/fixtures/files/analysis.csv")
    uploaded_file = Rack::Test::UploadedFile.new(csv_fixture, "text/csv")

    post dataset_datafiles_path(dataset), params: {
      datafile: {
        binary: uploaded_file,
        description: "Primary analysis file"
      }
    }

    post publish_dataset_path(dataset)

    expect(response).to redirect_to(dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Cannot publish: email address for all creators required.")
    expect(dataset.reload).to be_draft
  end

  it "shows richer public metadata while keeping depositor details private" do
    dataset = Dataset.create!(
      title: "Public Metadata Dataset",
      description: "A fully described dataset.",
      keywords: "climate,public",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-public",
      depositor_name: "Depositor Private",
      depositor_email: "private@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-1234567"
    )
    dataset.creators.create!(name: "Researcher One", email: "researcher@example.edu", contact: true, position: 1)
    dataset.contributors.create!(name: "Research Support", email: "support@example.edu", role: "Data Curator", position: 1)
    dataset.funders.create!(name: "U.S. Department of Energy (DOE)", identifier: "10.13039/100000015", award_number: "DE-12345", position: 1)
    dataset.related_materials.create!(title: "Project Article", uri: "https://example.org/article", relation_type: "IsSupplementTo", position: 1)
    dataset.datafiles.create!(binary_name: "analysis.csv", binary_size: 1024, description: "Tabular output")

    get dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Persistent URL")
    expect(response.body).to include("https://doi.org/10.5555/IDB-1234567")
    expect(response.body).to include("Additional Contact(s)")
    expect(response.body).to include("Funder")
    expect(response.body).to include("Related Materials")
    expect(response.body).to include("Research Support")
    expect(response.body).to include("Project Article")
    expect(response.body).to include("Tabular output")
    expect(response.body).not_to include("Depositor Private")
    expect(response.body).not_to include("researcher@example.edu")
    expect(response.body).not_to include("support@example.edu")
  end

  it "shows depositor details to admins on the dataset page" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    dataset = Dataset.create!(
      title: "Admin Metadata Dataset",
      description: "A fully described dataset.",
      keywords: "climate,admin",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-admin",
      depositor_name: "Depositor Private",
      depositor_email: "private@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-7654321"
    )
    dataset.creators.create!(name: "Researcher One", email: "researcher@example.edu", contact: true, position: 1)

    get dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Depositor")
    expect(response.body).to include("Depositor Private")
    expect(response.body).to include("private@example.edu")
    expect(response.body).to include("Corresponding Creator Email")
    expect(response.body).to include("researcher@example.edu")
  end

  it "rejects related materials with a URI but no relation type" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Related Material Validation Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    post dataset_related_materials_path(dataset), params: {
      related_material: {
        title: "Project Article",
        uri: "https://example.org/article",
        relation_type: "",
        position: 1
      }
    }

    expect(response).to redirect_to(edit_dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Relation type can't be blank")
    expect(dataset.related_materials).to be_empty
  end

  it "blocks publish when a related material URI is missing a relation type" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Publish Related Material Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator One",
        email: "one@example.edu",
        contact: true,
        position: 1
      }
    }

    dataset.related_materials.create!(title: "Draft Note", position: 1)
    dataset.related_materials.update_all(uri: "https://example.org/article", relation_type: nil)

    csv_fixture = Rails.root.join("test/fixtures/files/analysis.csv")
    uploaded_file = Rack::Test::UploadedFile.new(csv_fixture, "text/csv")

    post dataset_datafiles_path(dataset), params: {
      datafile: {
        binary: uploaded_file,
        description: "Primary analysis file"
      }
    }

    post publish_dataset_path(dataset)

    expect(response).to redirect_to(dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Cannot publish: relation type for each related material URI required.")
    expect(dataset.reload).to be_draft
  end

  it "blocks publish when embargo requires a release date" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    post datasets_path, params: {
      dataset: {
        title: "Embargo Publish Dataset",
        description: "desc",
        keywords: "k",
        subject: "s",
        license: "CC0",
        publisher: "Illinois Data Bank"
      }
    }
    dataset = Dataset.order(:created_at).last

    post dataset_creators_path(dataset), params: {
      creator: {
        name: "Creator One",
        email: "one@example.edu",
        contact: true,
        position: 1
      }
    }

    csv_fixture = Rails.root.join("test/fixtures/files/analysis.csv")
    uploaded_file = Rack::Test::UploadedFile.new(csv_fixture, "text/csv")

    post dataset_datafiles_path(dataset), params: {
      datafile: {
        binary: uploaded_file,
        description: "Primary analysis file"
      }
    }

    # Simulate legacy/imported invalid state so publish preflight handles it gracefully.
    dataset.update_columns(embargo: Dataset::EMBARGO_FILE, release_date: nil)

    post publish_dataset_path(dataset)

    expect(response).to redirect_to(dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Cannot publish: release date when embargo is file or metadata required.")
    expect(dataset.reload).to be_draft
  end

  it "creates a new draft version from a published dataset and preserves lineage" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    previous = Dataset.create!(
      title: "Versioned Dataset",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-2222222"
    )
    previous.creators.create!(name: "Researcher One", email: "researcher@example.edu", contact: true, position: 1)
    previous.creators.create!(name: "Researcher Two", email: "researcher2@example.edu", contact: false, position: 2)
    previous.contributors.create!(name: "Research Support", email: "support@example.edu", role: "Data Curator", position: 1)
    previous.funders.create!(name: "U.S. Department of Energy (DOE)", identifier: "10.13039/100000015", award_number: "DE-12345", position: 1)
    previous.related_materials.create!(title: "Project Article", uri: "https://example.org/article", relation_type: "IsSupplementTo", position: 1)

    post version_dataset_path(previous)

    new_dataset = Dataset.order(:created_at).last

    expect(response).to redirect_to(edit_dataset_path(new_dataset))
    expect(new_dataset).to be_draft
    expect(new_dataset.identifier).to be_nil
    expect(new_dataset.title).to eq(previous.title)
    expect(new_dataset.description).to eq(previous.description)
    expect(new_dataset.creators.pluck(:name)).to eq([ "Researcher One", "Researcher Two" ])
    expect(new_dataset.creators.find_by!(name: "Researcher One").contact).to be(true)
    expect(new_dataset.creators.find_by!(name: "Researcher Two").contact).to be(false)
    expect(new_dataset.corresponding_creator_name).to eq("Researcher One")
    expect(new_dataset.corresponding_creator_email).to eq("researcher@example.edu")
    expect(new_dataset.contributors.pluck(:name)).to eq([ "Research Support" ])
    expect(new_dataset.funders.pluck(:name)).to eq([ "U.S. Department of Energy (DOE)" ])
    expect(new_dataset.related_materials.find_by!(relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION).uri).to eq("https://doi.org/10.5555/IDB-2222222")
    expect(new_dataset.related_materials.find_by!(title: "Project Article").relation_type).to eq("IsSupplementTo")

    next_version_link = previous.related_materials.find_by!(relation_type: RelatedMaterial::VERSION_NEW_RELATION)
    expect(next_version_link.uri).to include("/datasets/#{new_dataset.key}")

    get dataset_path(previous)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).not_to include(new_dataset.key)

    get dataset_path(new_dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).to include(previous.key)
  end

  it "recalculates corresponding creator fields for a draft version after nested creator edits" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    previous = Dataset.create!(
      title: "Versioned Contact Dataset",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-3333333"
    )

    previous_primary = previous.creators.create!(
      name: "Primary Creator",
      email: "primary@example.edu",
      contact: true,
      position: 1
    )
    previous_secondary = previous.creators.create!(
      name: "Secondary Creator",
      email: "secondary@example.edu",
      contact: false,
      position: 2
    )

    post version_dataset_path(previous)
    version = Dataset.order(:created_at).last

    expect(response).to redirect_to(edit_dataset_path(version))
    expect(version.corresponding_creator_name).to eq("Primary Creator")
    expect(version.corresponding_creator_email).to eq("primary@example.edu")

    version_primary = version.creators.find_by!(name: previous_primary.name)
    version_secondary = version.creators.find_by!(name: previous_secondary.name)

    patch dataset_path(version), params: {
      dataset: {
        title: version.title,
        description: version.description,
        keywords: version.keywords,
        subject: version.subject,
        license: version.license,
        publisher: version.publisher,
        creators_attributes: [
          {
            id: version_primary.id,
            name: version_primary.name,
            email: version_primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: version_secondary.id,
            name: version_secondary.name,
            email: version_secondary.email,
            is_contact: true,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(version))
    version.reload
    expect(version_primary.reload.contact).to be(false)
    expect(version_primary.reload.is_contact).to be(false)
    expect(version_secondary.reload.contact).to be(true)
    expect(version_secondary.reload.is_contact).to be(true)
    expect(version.corresponding_creator_name).to eq("Secondary Creator")
    expect(version.corresponding_creator_email).to eq("secondary@example.edu")
  end

  it "blocks version creation for a depositor who does not own the dataset" do
    source = Dataset.create!(
      title: "Owned Version Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-1122334"
    )

    sign_in_as(email: "other@example.edu", name: "Other Depositor", role: "depositor")

    expect {
      post version_dataset_path(source)
    }.not_to change(Dataset, :count)

    expect(response).to redirect_to(root_path)
    follow_redirect!
    expect(response.body).to include("You are not authorized to perform this action.")
  end

  it "blocks version creation for datasets that are not published" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Draft Version Source",
      description: "Draft source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )

    expect {
      post version_dataset_path(source)
    }.not_to change(Dataset, :count)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("Only published datasets can be versioned.")
  end

  it "blocks version creation when a newer published version is already linked" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Source With Existing Successor",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-5566778"
    )

    existing_successor = Dataset.create!(
      title: "Existing Successor",
      description: "Already-started successor version.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-5566779"
    )
    existing_successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    expect {
      post version_dataset_path(source)
    }.not_to change(Dataset, :count)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("A newer version has already been started for this dataset.")
  end

  it "allows version creation when only a draft successor exists" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Source With Draft Successor",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-5566780"
    )

    draft_successor = Dataset.create!(
      title: "Draft Successor",
      description: "Draft successor version.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    draft_successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    expect {
      post version_dataset_path(source)
    }.to change(Dataset, :count).by(1)

    new_dataset = Dataset.order(:created_at).last
    expect(response).to redirect_to(edit_dataset_path(new_dataset))
    expect(new_dataset).to be_draft
  end

  it "returns a safe alert when create_version fails unexpectedly" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Source for Create Version Failure",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-6600118"
    )

    allow_any_instance_of(DatasetVersionBuilder).to receive(:call).and_raise(StandardError, "boom")

    post version_dataset_path(source)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("Could not create a new version right now. Please try again.")
    expect(response.body).not_to include("boom")
  end

  it "surfaces ArgumentError message when create_version raises ArgumentError" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Source for Create Version ArgumentError",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-6610118"
    )

    allow_any_instance_of(DatasetVersionBuilder).to receive(:call).and_raise(ArgumentError, "previous dataset must be published")

    post version_dataset_path(source)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("previous dataset must be published")
  end

  it "shows the version request link for an eligible owner" do
    source = Dataset.create!(
      title: "Eligible Version Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900112"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    link = Nokogiri::HTML(response.body).at_css("a[href='#{pre_version_dataset_path(source)}']")
    expect(link).to be_present
    expect(link.text.squish).to include("Request a version of this published dataset")
  end

  it "hides the version request link when a published successor version already exists" do
    source = Dataset.create!(
      title: "Source Hidden Version Button",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900113"
    )

    successor = Dataset.create!(
      title: "Existing Successor for Hidden Button",
      description: "Draft successor.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900213"
    )
    successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).css("a[href='#{pre_version_dataset_path(source)}']")).to be_empty
  end

  it "shows the version request link when only a draft successor exists" do
    source = Dataset.create!(
      title: "Source With Draft Successor Button",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900214"
    )

    successor = Dataset.create!(
      title: "Draft Successor for Visible Button",
      description: "Draft successor.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    link = Nokogiri::HTML(response.body).at_css("a[href='#{pre_version_dataset_path(source)}']")
    expect(link).to be_present
    expect(link.text.squish).to include("Request a version of this published dataset")
  end

  it "hides the version request link for a non-owner depositor" do
    source = Dataset.create!(
      title: "Eligible Source Hidden For Non-Owner",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900114"
    )

    sign_in_as(email: "other@example.edu", name: "Other Depositor", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).css("a[href='#{pre_version_dataset_path(source)}']")).to be_empty
  end

  it "lets a depositor submit a version request and shows acknowledgement" do
    User.create!(provider: "developer", uid: "admin@example.edu", email: "admin@example.edu", username: "admin", name: "Admin User", role: "admin")
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Request Flow Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900310"
    )

    get pre_version_dataset_path(source)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Information before requesting a new version")

    expect {
      post submit_version_request_dataset_path(source), params: { comment: "Need to add corrected analysis files." }
    }.to change(VersionRequest, :count).by(1)

    request = VersionRequest.order(:created_at).last
    expect(response).to redirect_to(version_acknowledge_dataset_path(source, version_request_id: request.id))

    follow_redirect!
    expect(response.body).to include("Thank you!")
    expect(response.body).to include("Your new version request has been submitted")
    expect(response.body).to include("within 1-2 business days")
    expect(response.body).to include("contact the Research Data Service team")
    expect(response.body).to include("Need to add corrected analysis files.")

    expect(request.status).to eq("pending")
    expect(request.requester_email).to eq("owner@example.edu")

    subjects = ActionMailer::Base.deliveries.map(&:subject)
    recipients = ActionMailer::Base.deliveries.flat_map(&:to)
    expect(subjects).to include("Version request submitted for #{source.key}")
    expect(subjects).to include("Your version request was received for #{source.key}")
    expect(recipients).to include("admin@example.edu", "owner@example.edu")

    curator_mail = ActionMailer::Base.deliveries.find { |message| message.subject == "Version request submitted for #{source.key}" }
    expect(curator_mail).to be_present
    expect(curator_mail.body.encoded).to include("awaiting curator review")
    expect(curator_mail.body.encoded).to include("Requester: Owner User (owner@example.edu)")
    expect(curator_mail.body.encoded).to include("/datasets/#{source.key}/version_controls")

    acknowledgement_mail = ActionMailer::Base.deliveries.find { |message| message.subject == "Your version request was received for #{source.key}" }
    expect(acknowledgement_mail).to be_present
    expect(acknowledgement_mail.body.encoded).to include("Thank you!")
    expect(acknowledgement_mail.body.encoded).to include("within 1-2 business days")
    expect(acknowledgement_mail.body.encoded).to include("contact the Research Data Service team")
  end

  it "allows version request submission for a metadata-embargoed published dataset" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Embargoed Request Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      embargo: Dataset::EMBARGO_METADATA,
      release_date: Date.current + 30,
      publication_state: :published,
      identifier: "10.5555/IDB-9900310"
    )

    expect {
      post submit_version_request_dataset_path(source), params: { comment: "Version while metadata embargoed." }
    }.to change(VersionRequest, :count).by(1)

    request = VersionRequest.order(:created_at).last
    expect(response).to redirect_to(version_acknowledge_dataset_path(source, version_request_id: request.id))
    expect(request.status).to eq("pending")
  end

  it "does not create a duplicate pending version request" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Duplicate Request Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900318"
    )

    existing_request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Already pending",
      requested_at: Time.current,
      status: :pending
    )

    expect {
      post submit_version_request_dataset_path(source), params: { comment: "Second request attempt" }
    }.not_to change(VersionRequest, :count)

    expect(response).to redirect_to(version_acknowledge_dataset_path(source, version_request_id: existing_request.id))
    follow_redirect!
    expect(response.body).to include("Current status:")
    expect(response.body).to include("Pending")
  end

  it "shows acknowledgement only for pending version requests" do
    source = Dataset.create!(
      title: "Acknowledgement Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900320"
    )

    pending_request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Pending acknowledgement request",
      requested_at: Time.current,
      status: :pending
    )

    approved_request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approved request",
      requested_at: Time.current,
      status: :approved,
      reviewed_at: Time.current,
      reviewed_by_uid: "admin@example.edu"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    get version_acknowledge_dataset_path(source, version_request_id: pending_request.id)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("within 1-2 business days")
    expect(response.body).to include("Your new version request has been submitted")

    get version_acknowledge_dataset_path(source, version_request_id: approved_request.id)
    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("No pending version request found.")
  end

  it "redirects when acknowledgement request id is missing" do
    source = Dataset.create!(
      title: "Missing Ack Request Id Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900321"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    get version_acknowledge_dataset_path(source)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("No pending version request found.")
  end

  it "allows an admin to approve a pending version request and create a draft" do
    source = Dataset.create!(
      title: "Admin Approval Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900311"
    )
    source.creators.create!(name: "Source Primary", email: "primary@example.edu", contact: true, position: 1)
    source.creators.create!(name: "Source Secondary", email: "secondary@example.edu", contact: false, position: 2)

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need a corrected v2",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    expect {
      post approve_version_request_dataset_path(source, version_request_id: request.id), params: { review_note: "Approved for update" }
    }.to change(Dataset, :count).by(1)

    new_dataset = Dataset.order(:created_at).last
    expect(response).to redirect_to(edit_dataset_path(new_dataset))
    expect(new_dataset.embargo).to eq(Dataset::EMBARGO_NONE)
    expect(new_dataset.release_date).to be_nil
    expect(new_dataset.creators.pluck(:name)).to eq([ "Source Primary", "Source Secondary" ])
    expect(new_dataset.creators.find_by!(name: "Source Primary").contact).to be(true)
    expect(new_dataset.creators.find_by!(name: "Source Secondary").contact).to be(false)
    expect(new_dataset.corresponding_creator_name).to eq("Source Primary")
    expect(new_dataset.corresponding_creator_email).to eq("primary@example.edu")

    version_primary = new_dataset.creators.find_by!(name: "Source Primary")
    version_secondary = new_dataset.creators.find_by!(name: "Source Secondary")

    patch dataset_path(new_dataset), params: {
      dataset: {
        title: new_dataset.title,
        description: new_dataset.description,
        keywords: new_dataset.keywords,
        subject: new_dataset.subject,
        license: new_dataset.license,
        publisher: new_dataset.publisher,
        creators_attributes: [
          {
            id: version_primary.id,
            name: version_primary.name,
            email: version_primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: version_secondary.id,
            name: version_secondary.name,
            email: version_secondary.email,
            is_contact: true,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(new_dataset))
    new_dataset.reload
    expect(version_primary.reload.contact).to be(false)
    expect(version_secondary.reload.contact).to be(true)
    expect(new_dataset.corresponding_creator_name).to eq("Source Secondary")
    expect(new_dataset.corresponding_creator_email).to eq("secondary@example.edu")

    get dataset_path(new_dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Corresponding Creator")
    expect(response.body).to include("Source Secondary")
    expect(response.body).to include("Source Primary; Source Secondary")

    request.reload
    expect(request.status).to eq("approved")
    expect(request.reviewed_by_uid).to eq("admin@example.edu")
    expect(request.approved_dataset_id).to eq(new_dataset.id)

    subjects = ActionMailer::Base.deliveries.map(&:subject)
    recipients = ActionMailer::Base.deliveries.flat_map(&:to)
    expect(subjects).to include("Your version request was approved for #{source.key}")
    expect(recipients).to include("owner@example.edu")

    approved_mail = ActionMailer::Base.deliveries.find { |message| message.subject == "Your version request was approved for #{source.key}" }
    expect(approved_mail).to be_present
    expect(approved_mail.body.encoded).to include("You can now edit your new version draft")
    expect(approved_mail.body.encoded).to include("/datasets/#{new_dataset.key}/edit")
  end

  it "resets embargo settings on drafts approved from metadata-embargoed sources" do
    source = Dataset.create!(
      title: "Embargoed Approval Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      embargo: Dataset::EMBARGO_METADATA,
      release_date: Date.current + 30,
      publication_state: :published,
      identifier: "10.5555/IDB-9900317"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Create embargo-reset draft",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "curator@example.edu", name: "Curator User", role: "curator")

    post approve_version_request_dataset_path(source, version_request_id: request.id), params: { review_note: "Approved with reset" }

    new_dataset = Dataset.order(:created_at).last
    expect(response).to redirect_to(edit_dataset_path(new_dataset))
    expect(new_dataset.embargo).to eq(Dataset::EMBARGO_NONE)
    expect(new_dataset.release_date).to be_nil
  end

  it "clears corresponding creator fields on approved drafts when nested edits remove all contacts" do
    source = Dataset.create!(
      title: "Admin Approval Contact Clear Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900312"
    )
    source.creators.create!(name: "Source Primary", email: "primary@example.edu", contact: true, position: 1)
    source.creators.create!(name: "Source Secondary", email: "secondary@example.edu", contact: false, position: 2)

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need a corrected v2 with contact changes",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post approve_version_request_dataset_path(source, version_request_id: request.id), params: { review_note: "Approved for contact clear check" }

    version = Dataset.order(:created_at).last
    expect(response).to redirect_to(edit_dataset_path(version))
    expect(version.corresponding_creator_name).to eq("Source Primary")
    expect(version.corresponding_creator_email).to eq("primary@example.edu")

    version_primary = version.creators.find_by!(name: "Source Primary")
    version_secondary = version.creators.find_by!(name: "Source Secondary")

    patch dataset_path(version), params: {
      dataset: {
        title: version.title,
        description: version.description,
        keywords: version.keywords,
        subject: version.subject,
        license: version.license,
        publisher: version.publisher,
        creators_attributes: [
          {
            id: version_primary.id,
            name: version_primary.name,
            email: version_primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: version_secondary.id,
            name: version_secondary.name,
            email: version_secondary.email,
            is_contact: false,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(version))
    version.reload
    expect(version_primary.reload.contact).to be(false)
    expect(version_primary.reload.is_contact).to be(false)
    expect(version_secondary.reload.contact).to be(false)
    expect(version_secondary.reload.is_contact).to be(false)
    expect(version.corresponding_creator_name).to be_nil
    expect(version.corresponding_creator_email).to be_nil

    get dataset_path(version)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("No corresponding creator provided.")
    expect(response.body).not_to include("Corresponding Creator Email")
    expect(response.body).to include("Source Primary; Source Secondary")
  end

  it "redirects approve action back to version controls when initiated there" do
    source = Dataset.create!(
      title: "Approve Redirect Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900410"
    )
    source.creators.create!(name: "Source Primary", email: "primary@example.edu", contact: true, position: 1)
    source.creators.create!(name: "Source Secondary", email: "secondary@example.edu", contact: false, position: 2)

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need approved redirect",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    expect {
      post approve_version_request_dataset_path(source, version_request_id: request.id), params: { from: "version_controls", review_note: "Approved from controls" }
    }.to change(Dataset, :count).by(1)

    new_dataset = Dataset.order(:created_at).last
    expect(new_dataset).to be_draft
    expect(new_dataset.creators.pluck(:name)).to eq([ "Source Primary", "Source Secondary" ])
    expect(new_dataset.creators.find_by!(name: "Source Primary").contact).to be(true)
    expect(new_dataset.creators.find_by!(name: "Source Secondary").contact).to be(false)
    expect(new_dataset.corresponding_creator_name).to eq("Source Primary")
    expect(new_dataset.corresponding_creator_email).to eq("primary@example.edu")

    request.reload
    expect(request.status).to eq("approved")
    expect(request.review_note).to eq("Approved from controls")
    expect(request.approved_dataset_id).to eq(new_dataset.id)

    expect(response).to redirect_to(version_controls_dataset_path(source))
    follow_redirect!
    expect(response.body).to include("Version request approved. Draft")
    expect(response.body).to include("Draft created: #{new_dataset.key}")
  end

  it "clears corresponding creator fields when approved from version controls and nested edits remove all contacts" do
    source = Dataset.create!(
      title: "Approve Controls Contact Clear Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900411"
    )
    source.creators.create!(name: "Source Primary", email: "primary@example.edu", contact: true, position: 1)
    source.creators.create!(name: "Source Secondary", email: "secondary@example.edu", contact: false, position: 2)

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need approved redirect contact clear",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post approve_version_request_dataset_path(source, version_request_id: request.id), params: { from: "version_controls", review_note: "Approved from controls for clear" }

    request.reload
    version = Dataset.find(request.approved_dataset_id)

    expect(response).to redirect_to(version_controls_dataset_path(source))
    expect(version.corresponding_creator_name).to eq("Source Primary")
    expect(version.corresponding_creator_email).to eq("primary@example.edu")

    version_primary = version.creators.find_by!(name: "Source Primary")
    version_secondary = version.creators.find_by!(name: "Source Secondary")

    patch dataset_path(version), params: {
      dataset: {
        title: version.title,
        description: version.description,
        keywords: version.keywords,
        subject: version.subject,
        license: version.license,
        publisher: version.publisher,
        creators_attributes: [
          {
            id: version_primary.id,
            name: version_primary.name,
            email: version_primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: version_secondary.id,
            name: version_secondary.name,
            email: version_secondary.email,
            is_contact: false,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(version))

    version.reload
    expect(version_primary.reload.contact).to be(false)
    expect(version_primary.reload.is_contact).to be(false)
    expect(version_secondary.reload.contact).to be(false)
    expect(version_secondary.reload.is_contact).to be(false)
    expect(version.corresponding_creator_name).to be_nil
    expect(version.corresponding_creator_email).to be_nil
  end

  it "allows an admin to reject a pending version request" do
    source = Dataset.create!(
      title: "Admin Rejection Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900315"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need correction",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    expect {
      post reject_version_request_dataset_path(source, version_request_id: request.id), params: { review_note: "Needs additional detail" }
    }.not_to change(Dataset, :count)

    expect(response).to redirect_to(dataset_path(source))

    request.reload
    expect(request.status).to eq("rejected")
    expect(request.reviewed_by_uid).to eq("admin@example.edu")
    expect(request.review_note).to eq("Needs additional detail")
    expect(request.approved_dataset_id).to be_nil
  end

  it "redirects reject action back to version controls when initiated there" do
    source = Dataset.create!(
      title: "Reject Redirect Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900411"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need rejected redirect",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post reject_version_request_dataset_path(source, version_request_id: request.id), params: { from: "version_controls", review_note: "Rejected from controls" }

    expect(response).to redirect_to(version_controls_dataset_path(source))
    follow_redirect!
    expect(response.body).to include("Version request rejected.")

    expect(response.body).to include("Rejected request from Owner User")
    expect(response.body).to include("Reviewed by admin@example.edu")
    expect(response.body).to include("Review note: Rejected from controls")
    expect(response.body).not_to include("Draft created:")
  end

  it "shows approved and rejected version requests in the correct version controls sections after action-driven reviews" do
    source = Dataset.create!(
      title: "Version Controls Action Flow Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900412"
    )

    first_request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approve this one",
      requested_at: 2.days.ago,
      status: :pending
    )
    second_request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Reject this one",
      requested_at: 1.day.ago,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post approve_version_request_dataset_path(source, version_request_id: first_request.id), params: { from: "version_controls", review_note: "Approved from action flow" }
    approved_draft = Dataset.order(:created_at).last

    post reject_version_request_dataset_path(source, version_request_id: second_request.id), params: { from: "version_controls", review_note: "Rejected from action flow" }

    get version_controls_dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Approved request from Owner User")
    expect(response.body).to include("Rejected request from Owner User")
    expect(response.body).to include("Reviewed by admin@example.edu")
    expect(response.body).to include("Review note: Approved from action flow")
    expect(response.body).to include("Review note: Rejected from action flow")
    expect(response.body).to include("Draft created: #{approved_draft.key}")
    expect(response.body).to include(edit_dataset_path(approved_draft))
    expect(response.body).not_to include("Draft created: #{source.key}")
  end

  it "redirects approve not-found errors back to version controls when initiated there" do
    source = Dataset.create!(
      title: "Approve Not Found Redirect Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900412"
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post approve_version_request_dataset_path(source, version_request_id: 999_999), params: { from: "version_controls" }

    expect(response).to redirect_to(version_controls_dataset_path(source))
    follow_redirect!
    expect(response.body).to include("No pending version request found.")
  end

  it "redirects reject not-found errors back to version controls when initiated there" do
    source = Dataset.create!(
      title: "Reject Not Found Redirect Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900413"
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post reject_version_request_dataset_path(source, version_request_id: 999_999), params: { from: "version_controls" }

    expect(response).to redirect_to(version_controls_dataset_path(source))
    follow_redirect!
    expect(response.body).to include("No pending version request found.")
  end

  it "redirects approve processing errors back to version controls when initiated there" do
    source = Dataset.create!(
      title: "Approve Error Redirect Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900414"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need approved redirect error",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    allow_any_instance_of(DatasetVersionBuilder).to receive(:call).and_raise(StandardError, "boom")

    post approve_version_request_dataset_path(source, version_request_id: request.id), params: { from: "version_controls" }

    expect(response).to redirect_to(version_controls_dataset_path(source))
    follow_redirect!
    expect(response.body).to include("Could not approve the version request right now. Please try again.")
    expect(response.body).not_to include("boom")
  end

  it "shows optional curator review note fields on version controls for admins" do
    source = Dataset.create!(
      title: "Admin Pending Queue Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900319"
    )

    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Pending request for admin queue",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Curator Controls")
    expect(response.body).to include("Version Controls")
    expect(response.body).not_to include("Pending Version Requests")
    expect(response.body).not_to include("Approve and Create Draft")
    expect(response.body).not_to include("Reject Request")

    get version_controls_dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Pending Version Requests")
    expect(response.body).to include("Curator review note (optional)")
    expect(response.body).to include("Approve and Create Draft")
    expect(response.body).to include("Reject Request")
  end

  it "allows a curator to access version controls and approve a pending version request" do
    source = Dataset.create!(
      title: "Curator Approval Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900316"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Curator can approve this",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "curator@example.edu", name: "Curator User", role: "curator")

    get version_controls_dataset_path(source)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Pending Version Requests")

    expect {
      post approve_version_request_dataset_path(source, version_request_id: request.id), params: { review_note: "Approved by curator" }
    }.to change(Dataset, :count).by(1)

    request.reload
    expect(request.status).to eq("approved")
    expect(request.reviewed_by_uid).to eq("curator@example.edu")
  end

  it "blocks non-curator approval of a version request" do
    source = Dataset.create!(
      title: "Unauthorized Approval Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900312"
    )

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need a corrected v2",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    expect {
      post approve_version_request_dataset_path(source, version_request_id: request.id)
    }.not_to change(Dataset, :count)

    expect(response).to redirect_to(root_path)
    follow_redirect!
    expect(response.body).to include("You are not authorized to perform this action.")
  end

  it "does not allow version request submission when dataset is ineligible" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Ineligible Request Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900313"
    )

    successor = Dataset.create!(
      title: "Existing Published Successor",
      description: "Published successor dataset.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900314"
    )
    successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    expect {
      post submit_version_request_dataset_path(source), params: { comment: "Please allow new version." }
    }.not_to change(VersionRequest, :count)

    expect(response).to redirect_to(dataset_path(source))
    follow_redirect!
    expect(response.body).to include("A newer version has already been started for this dataset.")
  end

  it "shows version request entries to the dataset owner without the legacy heading text" do
    source = Dataset.create!(
      title: "Owner Request History Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900316"
    )

    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Pending update request",
      requested_at: 2.days.ago,
      status: :pending
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Rejected update request",
      requested_at: 1.day.ago,
      status: :rejected,
      reviewed_at: Time.current,
      reviewed_by_uid: "admin@example.edu",
      review_note: "Please include detailed change scope"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    link = Nokogiri::HTML(response.body).at_css("a[href='#{pre_version_dataset_path(source)}']")
    expect(link).to be_present
    expect(link.text.squish).to include("Request a version of this published dataset")
    expect(response.body).not_to include("Version Request History")
    expect(response.body).to include("Pending request from Owner User")
    expect(response.body).to include("Rejected request from Owner User")
    expect(response.body).to include("Please include detailed change scope")
    expect(response.body.index("Rejected request from Owner User")).to be < response.body.index("Pending request from Owner User")
  end

  it "hides version request history from non-owners" do
    source = Dataset.create!(
      title: "Private Request History Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900317"
    )

    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Pending private request",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "other@example.edu", name: "Other Depositor", role: "depositor")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("Version Request History")
    expect(response.body).not_to include("Pending private request")
  end

  it "allows an admin to create a new version for another depositor's published dataset" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    source = Dataset.create!(
      title: "Admin Version Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900115"
    )

    expect {
      post version_dataset_path(source)
    }.to change(Dataset, :count).by(1)

    new_dataset = Dataset.order(:created_at).last
    expect(response).to redirect_to(edit_dataset_path(new_dataset))
    expect(new_dataset).to be_draft
  end

  it "shows the version creation link to admins when dataset is eligible" do
    source = Dataset.create!(
      title: "Admin Eligible Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900116"
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    link = Nokogiri::HTML(response.body).at_css("a[href='#{version_dataset_path(source)}']")
    expect(link).to be_present
    expect(link.text.squish).to include("Create a version of this published dataset")
  end

  it "hides the version creation link from admins when a published successor makes dataset ineligible" do
    source = Dataset.create!(
      title: "Admin Ineligible Source",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900117"
    )

    successor = Dataset.create!(
      title: "Existing Admin Successor",
      description: "Draft successor.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900217"
    )
    successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(Nokogiri::HTML(response.body).css("a[href='#{version_dataset_path(source)}']")).to be_empty
  end

  it "copies files from previous version into a draft version dataset" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    previous = Dataset.create!(
      title: "Source for File Copy",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9900118"
    )

    csv_fixture = Rails.root.join("test/fixtures/files/analysis.csv")
    attached = previous.datafiles.create!(description: "Attached source")
    attached.binary.attach(io: File.open(csv_fixture), filename: "analysis.csv", content_type: "text/csv")
    attached.sync_metadata_from_attachment!
    attached.save!
    previous.datafiles.create!(
      binary_name: "remote.csv",
      binary_size: 64,
      description: "Storage source",
      storage_root: "medusa",
      storage_key: "path/to/remote.csv"
    )

    post version_dataset_path(previous)
    version = Dataset.order(:created_at).last

    expect(response).to redirect_to(edit_dataset_path(version))
    get edit_dataset_path(version)
    expect(response.body).to include("Copy Files from Previous Version")

    post copy_version_files_dataset_path(version)

    expect(response).to redirect_to(edit_dataset_path(version))
    follow_redirect!
    expect(response.body).to include("Copied 2 file(s) from the previous version")

    version.reload
    expect(version.datafiles.count).to eq(2)
    expect(version.datafiles.find_by!(binary_name: "analysis.csv").binary).to be_attached
    expect(version.datafiles.find_by!(storage_key: "path/to/remote.csv").binary_name).to eq("remote.csv")

    post copy_version_files_dataset_path(version)
    follow_redirect!
    expect(response.body).to include("skipped 2 duplicate(s)")
    expect(version.reload.datafiles.count).to eq(2)
  end

  it "blocks copy_version_files for a non-owner depositor" do
    previous = Dataset.create!(
      title: "Source for Unauthorized Copy",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-4400118"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    post version_dataset_path(previous)
    version = Dataset.order(:created_at).last

    sign_in_as(email: "other@example.edu", name: "Other Depositor", role: "depositor")

    post copy_version_files_dataset_path(version)

    expect(response).to redirect_to(root_path)
    follow_redirect!
    expect(response.body).to include("You are not authorized to perform this action.")
  end

  it "rejects copy_version_files when target dataset is published" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    dataset = Dataset.create!(
      title: "Published Target",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-5500118"
    )

    post copy_version_files_dataset_path(dataset)

    expect(response).to redirect_to(edit_dataset_path(dataset))
    follow_redirect!
    expect(response.body).to include("Version files can only be copied into a draft dataset.")
  end

  it "rejects copy_version_files when previous version dataset cannot be resolved" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    version = Dataset.create!(
      title: "Draft With Unresolvable Previous",
      description: "Draft dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    version.related_materials.create!(
      title: "Unknown Previous",
      uri: "https://doi.org/10.5555/IDB-UNRESOLVABLE",
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    post copy_version_files_dataset_path(version)

    expect(response).to redirect_to(edit_dataset_path(version))
    follow_redirect!
    expect(response.body).to include("No previous version dataset found to copy files from.")
  end

  it "returns a safe alert when copy_version_files fails unexpectedly" do
    previous = Dataset.create!(
      title: "Source for Failure Case",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-7700118"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    post version_dataset_path(previous)
    version = Dataset.order(:created_at).last

    allow_any_instance_of(DatasetVersionFileCopyService).to receive(:call).and_raise(StandardError, "boom")

    post copy_version_files_dataset_path(version)

    expect(response).to redirect_to(edit_dataset_path(version))
    follow_redirect!
    expect(response.body).to include("Could not copy files from the previous version. Please try again.")
    expect(response.body).not_to include("boom")
  end

  it "does not show copy files button on non-version drafts" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    dataset = Dataset.create!(
      title: "Regular Draft",
      description: "Draft without previous relation.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )

    get edit_dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).not_to include("Copy Files from Previous Version")
    expect(response.body).not_to include("Versions in Illinois Data Bank")
  end

  it "shows external previous-version URI fallback on edit page when local dataset is unavailable" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    version = Dataset.create!(
      title: "Version With External Previous URI",
      description: "Draft with external lineage only.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    version.related_materials.create!(
      title: "Legacy Published Dataset",
      uri: "https://doi.org/10.5555/IDB-DOES-NOT-EXIST",
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    get edit_dataset_path(version)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Legacy Published Dataset")
    expect(response.body).to include("https://doi.org/10.5555/IDB-DOES-NOT-EXIST")
  end

  it "shows external next-version URI fallback on show and edit pages when local successor is unavailable" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    dataset = Dataset.create!(
      title: "Dataset With External Next URI",
      description: "Published dataset with external successor link.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-3030303"
    )
    dataset.related_materials.create!(
      title: "External Successor Dataset",
      uri: "https://doi.org/10.5555/IDB-NEXT-ONLY",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )

    get dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")

    get edit_dataset_path(dataset)
    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Edit Dataset")
  end

  it "does not expose draft successor details to guests on published source pages" do
    source = Dataset.create!(
      title: "Public Source With Draft Successor",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9090909"
    )

    draft_successor = Dataset.create!(
      title: "Hidden Draft Successor",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    draft_successor.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).not_to include("Hidden Draft Successor")
    expect(response.body).not_to include(draft_successor.key)
  end

  it "shows versions panel with published entries for guests and includes newer-version banner" do
    source = Dataset.create!(
      title: "Guest Versions Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8000001"
    )

    newer = Dataset.create!(
      title: "Guest Versions Newer",
      description: "Published successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8000002"
    )
    newer.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    draft_successor = Dataset.create!(
      title: "Guest Versions Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    source.related_materials.create!(
      title: draft_successor.title,
      uri: "https://example.test/datasets/#{draft_successor.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 2
    )

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("A newer version of this dataset is available.")
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).to include("Guest Versions Newer")
    expect(response.body).not_to include("Guest Versions Draft")
  end

  it "hides draft entries in versions panel from owners" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    source = Dataset.create!(
      title: "Owner Versions Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8100001"
    )

    draft_successor = Dataset.create!(
      title: "Owner Versions Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    source.related_materials.create!(
      title: draft_successor.title,
      uri: "https://example.test/datasets/#{draft_successor.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).not_to include("Owner Versions Draft")
    expect(response.body).not_to include(draft_successor.key)
  end

  it "shows draft entries in versions panel to admins" do
    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    source = Dataset.create!(
      title: "Admin Versions Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8100002"
    )

    draft_successor = Dataset.create!(
      title: "Admin Versions Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    source.related_materials.create!(
      title: draft_successor.title,
      uri: "https://example.test/datasets/#{draft_successor.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Versions in Illinois Data Bank")
    expect(response.body).to include("Admin Versions Draft")
  end

  it "shows version controls to admins" do
    source = Dataset.create!(
      title: "Version Controls Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100001"
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Need to revise the dataset.",
      requested_at: Time.current,
      status: :pending
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Version Controls")
    expect(response.body).to include("Pending Version Requests")
    expect(response.body).to include("Need to revise the dataset.")
  end

  it "shows reviewed requests grouped with reviewer metadata and newest-first ordering" do
    source = Dataset.create!(
      title: "Version Controls Reviewed Grouping Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100004"
    )
    approved_draft = Dataset.create!(
      title: "Reviewed Grouping Approved Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )

    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approved older",
      requested_at: 3.days.ago,
      status: :approved,
      reviewed_at: 2.days.ago,
      reviewed_by_uid: "curator-1@example.edu",
      review_note: "Older approved note",
      approved_dataset: approved_draft
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approved newer",
      requested_at: 2.days.ago,
      status: :approved,
      reviewed_at: 1.day.ago,
      reviewed_by_uid: "curator-2@example.edu",
      review_note: "Newer approved note"
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Rejected older",
      requested_at: 2.days.ago,
      status: :rejected,
      reviewed_at: 1.day.ago,
      reviewed_by_uid: "curator-3@example.edu",
      review_note: "Older rejected note"
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Rejected newer",
      requested_at: 1.day.ago,
      status: :rejected,
      reviewed_at: Time.current,
      reviewed_by_uid: "curator-4@example.edu",
      review_note: "Newer rejected note"
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Approved Requests")
    expect(response.body).to include("Rejected Requests")
    expect(response.body).to include("Reviewed by curator-2@example.edu")
    expect(response.body).to include("Reviewed by curator-4@example.edu")
    expect(response.body).to include("Draft created: #{approved_draft.key}")
    expect(response.body).not_to include("Draft created: #{source.key}")

    expect(response.body.index("Newer approved note")).to be < response.body.index("Older approved note")
    expect(response.body.index("Newer rejected note")).to be < response.body.index("Older rejected note")
  end

  it "keeps approved request metadata and draft links visible after contact edits on the approved draft" do
    source = Dataset.create!(
      title: "Reviewed Request Robustness Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100005"
    )
    source.creators.create!(name: "Draft Primary", email: "primary@example.edu", contact: true, position: 1)
    source.creators.create!(name: "Draft Secondary", email: "secondary@example.edu", contact: false, position: 2)

    approved_draft = Dataset.create!(
      title: "Reviewed Request Robustness Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    approved_draft.related_materials.create!(
      title: source.title,
      uri: source.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )
    source.related_materials.create!(
      title: approved_draft.title,
      uri: "https://example.test/datasets/#{approved_draft.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )
    primary = approved_draft.creators.create!(name: "Draft Primary", email: "primary@example.edu", contact: true, row_position: 1)
    secondary = approved_draft.creators.create!(name: "Draft Secondary", email: "secondary@example.edu", contact: false, row_position: 2)

    request = source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approved request with linked draft",
      requested_at: Time.current,
      status: :approved,
      reviewed_at: Time.current,
      reviewed_by_uid: "curator-5@example.edu",
      review_note: "Reviewed with linked draft",
      approved_dataset: approved_draft
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    patch dataset_path(approved_draft), params: {
      dataset: {
        title: approved_draft.title,
        description: approved_draft.description,
        keywords: approved_draft.keywords,
        subject: approved_draft.subject,
        license: approved_draft.license,
        publisher: approved_draft.publisher,
        creators_attributes: [
          {
            id: primary.id,
            name: primary.name,
            email: primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: secondary.id,
            name: secondary.name,
            email: secondary.email,
            is_contact: true,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(approved_draft))
    expect(approved_draft.reload.corresponding_creator_name).to eq("Draft Secondary")

    patch dataset_path(approved_draft), params: {
      dataset: {
        title: approved_draft.title,
        description: approved_draft.description,
        keywords: approved_draft.keywords,
        subject: approved_draft.subject,
        license: approved_draft.license,
        publisher: approved_draft.publisher,
        creators_attributes: [
          {
            id: primary.id,
            name: primary.name,
            email: primary.email,
            is_contact: false,
            row_position: 1
          },
          {
            id: secondary.id,
            name: secondary.name,
            email: secondary.email,
            is_contact: false,
            row_position: 2
          }
        ]
      }
    }

    expect(response).to redirect_to(dataset_path(approved_draft))
    expect(approved_draft.reload.corresponding_creator_name).to be_nil
    expect(approved_draft.reload.corresponding_creator_email).to be_nil

    get version_controls_dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Reviewed by curator-5@example.edu")
    expect(response.body).to include("Review note: Reviewed with linked draft")
    expect(response.body).to include("Draft created: #{approved_draft.key}")
    expect(response.body).to include(edit_dataset_path(approved_draft))

    request.reload
    expect(request.approved_dataset_id).to eq(approved_draft.id)

    get version_controls_dataset_path(approved_draft)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Difference Summary")

    document = Nokogiri::HTML(response.body)
    creators_heading = document.css("h3").find { |heading| heading.text.squish == "Creators" }
    funders_heading = document.css("h3").find { |heading| heading.text.squish == "Funders" }
    materials_heading = document.css("h3").find { |heading| heading.text.squish == "Related Materials (non-version)" }

    expect(creators_heading.xpath("following-sibling::p[1]").text.squish).to eq("Added: none")
    expect(creators_heading.xpath("following-sibling::p[2]").text.squish).to eq("Removed: none")
    expect(funders_heading.xpath("following-sibling::p[1]").text.squish).to eq("Added: none")
    expect(funders_heading.xpath("following-sibling::p[2]").text.squish).to eq("Removed: none")
    expect(materials_heading.xpath("following-sibling::p[1]").text.squish).to eq("Added: none")
    expect(materials_heading.xpath("following-sibling::p[2]").text.squish).to eq("Removed: none")
  end

  it "shows difference summary on version controls when previous version exists" do
    previous = Dataset.create!(
      title: "Comparison Source",
      description: "Original description.",
      keywords: "alpha,beta",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100010"
    )
    previous.creators.create!(name: "Creator Old", email: "old@example.edu", contact: true, position: 1)
    previous.funders.create!(name: "Old Funder", identifier: "10.1234/old", award_number: "OLD-1", position: 1)
    previous.related_materials.create!(title: "Old Material", uri: "https://example.org/old", relation_type: "IsSupplementTo", position: 1)
    previous.datafiles.create!(binary_name: "old.csv", binary_size: 10)

    current = Dataset.create!(
      title: "Comparison Source Revised",
      description: "Updated description.",
      keywords: "alpha,gamma",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    current.related_materials.create!(
      title: previous.title,
      uri: previous.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )
    current.creators.create!(name: "Creator New", email: "new@example.edu", contact: true, position: 1)
    current.funders.create!(name: "New Funder", identifier: "10.1234/new", award_number: "NEW-1", position: 1)
    current.related_materials.create!(title: "New Material", uri: "https://example.org/new", relation_type: "IsSupplementTo", position: 2)
    current.datafiles.create!(binary_name: "new.csv", binary_size: 20)

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(current)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Difference Summary")
    expect(response.body).to include("Comparison Source Revised")
    expect(response.body).to include("Original description.")
    expect(response.body).to include("Creator New")
    expect(response.body).to include("Creator Old")
    expect(response.body).to include("new.csv")
    expect(response.body).to include("old.csv")
  end

  it "shows no creator add/remove diff when only contact flags change" do
    previous = Dataset.create!(
      title: "Creator Contact Diff Source",
      description: "Original description.",
      keywords: "alpha,beta",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100011"
    )
    previous.creators.create!(name: "Creator Same", email: "same@example.edu", contact: true, position: 1)
    previous.funders.create!(name: "Funder Same", identifier: "10.1234/same", award_number: "SAME-1", position: 1)
    previous.related_materials.create!(title: "Material Same", uri: "https://example.org/same", relation_type: "IsSupplementTo", position: 1)

    current = Dataset.create!(
      title: "Creator Contact Diff Source",
      description: "Original description.",
      keywords: "alpha,beta",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    current.related_materials.create!(
      title: previous.title,
      uri: previous.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )
    current.creators.create!(name: "Creator Same", email: "same@example.edu", contact: false, position: 1)
    current.funders.create!(name: "Funder Same", identifier: "10.1234/same", award_number: "SAME-1", position: 1)
    current.related_materials.create!(title: "Material Same", uri: "https://example.org/same", relation_type: "IsSupplementTo", position: 2)

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(current)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Difference Summary")

    document = Nokogiri::HTML(response.body)
    creators_heading = document.css("h3").find { |heading| heading.text.squish == "Creators" }

    expect(creators_heading).to be_present

    added_line = creators_heading.xpath("following-sibling::p[1]").text.squish
    removed_line = creators_heading.xpath("following-sibling::p[2]").text.squish

    expect(added_line).to eq("Added: none")
    expect(removed_line).to eq("Removed: none")

    funders_heading = document.css("h3").find { |heading| heading.text.squish == "Funders" }
    expect(funders_heading).to be_present

    funders_added_line = funders_heading.xpath("following-sibling::p[1]").text.squish
    funders_removed_line = funders_heading.xpath("following-sibling::p[2]").text.squish

    expect(funders_added_line).to eq("Added: none")
    expect(funders_removed_line).to eq("Removed: none")

    materials_heading = document.css("h3").find { |heading| heading.text.squish == "Related Materials (non-version)" }
    expect(materials_heading).to be_present

    materials_added_line = materials_heading.xpath("following-sibling::p[1]").text.squish
    materials_removed_line = materials_heading.xpath("following-sibling::p[2]").text.squish

    expect(materials_added_line).to eq("Added: none")
    expect(materials_removed_line).to eq("Removed: none")
  end

  it "shows version file copy controls on version controls for draft versions" do
    previous = Dataset.create!(
      title: "Controls Copy Previous",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100020"
    )

    draft = Dataset.create!(
      title: "Controls Copy Draft",
      description: "Draft successor.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    draft.related_materials.create!(
      title: previous.title,
      uri: previous.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(draft)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Version File Copy")
    expect(response.body).to include("Copy Files from Previous Version")
  end

  it "copies files from version controls and redirects back to version controls" do
    previous = Dataset.create!(
      title: "Controls Copy Redirect Previous",
      description: "Published source dataset.",
      keywords: "v1",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100021"
    )
    previous.datafiles.create!(
      binary_name: "remote.csv",
      binary_size: 64,
      description: "Storage source",
      storage_root: "medusa",
      storage_key: "path/to/remote.csv"
    )

    draft = Dataset.create!(
      title: "Controls Copy Redirect Draft",
      description: "Draft successor.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    draft.related_materials.create!(
      title: previous.title,
      uri: previous.persistent_url,
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")

    post copy_version_files_dataset_path(draft), params: { from: "version_controls" }

    expect(response).to redirect_to(version_controls_dataset_path(draft))
    follow_redirect!
    expect(response.body).to include("Copied 1 file(s) from the previous version")
    expect(draft.reload.datafiles.find_by!(storage_key: "path/to/remote.csv").binary_name).to eq("remote.csv")
  end

  it "shows unresolved previous-version notice on version controls when previous cannot be resolved" do
    draft = Dataset.create!(
      title: "Controls Unresolved Previous Draft",
      description: "Draft successor with unresolved previous.",
      keywords: "v2",
      subject: "Earth Systems",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    draft.related_materials.create!(
      title: "Unknown Previous",
      uri: "https://doi.org/10.5555/IDB-UNKNOWN-PREVIOUS",
      relation_type: RelatedMaterial::VERSION_PREVIOUS_RELATION,
      position: 1
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get version_controls_dataset_path(draft)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Previous Version Resolution")
    expect(response.body).to include("No previous version found for this dataset.")
    expect(response.body).to include("https://doi.org/10.5555/IDB-UNKNOWN-PREVIOUS")
    expect(response.body).not_to include("Copy Files from Previous Version")
  end

  it "hides version controls from depositors" do
    source = Dataset.create!(
      title: "Version Controls Access Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100002"
    )

    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")
    get version_controls_dataset_path(source)

    expect(response).to redirect_to(root_path)
    follow_redirect!
    expect(response.body).to include("You are not authorized to perform this action.")
  end

  it "shows version controls entry link to admins on dataset show" do
    source = Dataset.create!(
      title: "Version Controls Link Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100003"
    )
    approved_draft = Dataset.create!(
      title: "Version Controls Link Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Approved for link test",
      requested_at: 2.days.ago,
      status: :approved,
      reviewed_at: 1.day.ago,
      review_note: "Approved on show page test",
      approved_dataset: approved_draft
    )
    source.version_requests.create!(
      requester_uid: "owner@example.edu",
      requester_email: "owner@example.edu",
      requester_name: "Owner User",
      comment: "Rejected for link test",
      requested_at: 1.day.ago,
      status: :rejected,
      reviewed_at: Time.current,
      review_note: "Rejected on show page test"
    )

    sign_in_as(email: "admin@example.edu", name: "Admin User", role: "admin")
    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("Curator Controls")
    expect(response.body).to include("Version Controls")
    expect(response.body).to include("Approved request from Owner User")
    expect(response.body).to include("Rejected request from Owner User")
    expect(response.body).to include("Submitted")
    expect(response.body).to include("Review note: Approved on show page test")
    expect(response.body).to include("Review note: Rejected on show page test")
    expect(response.body).to include("Draft created: #{approved_draft.key}")
  end

  it "links newer-version banner to latest published version through an intermediate draft" do
    source = Dataset.create!(
      title: "Mixed Chain Source",
      description: "Published dataset.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8300001"
    )

    draft_successor = Dataset.create!(
      title: "Mixed Chain Draft",
      description: "Draft successor.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :draft
    )
    source.related_materials.create!(
      title: draft_successor.title,
      uri: "https://example.test/datasets/#{draft_successor.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )

    newest_published = Dataset.create!(
      title: "Mixed Chain Latest",
      description: "Published successor beyond draft.",
      keywords: "k",
      subject: "s",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-version",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-8300002"
    )
    draft_successor.related_materials.create!(
      title: newest_published.title,
      uri: "https://example.test/datasets/#{newest_published.key}",
      relation_type: RelatedMaterial::VERSION_NEW_RELATION,
      position: 1
    )

    get dataset_path(source)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("A newer version of this dataset is available.")
    expect(response.body).to include(%(href="/datasets/#{newest_published.key}"))
    expect(response.body).not_to include(%(href="/datasets/#{draft_successor.key}"))
  end

  it "shows legacy-equivalent preview labels for part text and archive listings" do
    sign_in_as(email: "owner@example.edu", name: "Owner User", role: "depositor")

    dataset = Dataset.create!(
      title: "Preview Labels Dataset",
      description: "Dataset with multiple preview label types.",
      keywords: "preview,labels",
      subject: "Data Science",
      license: "CC0",
      publisher: "Illinois Data Bank",
      owner_uid: "owner-preview",
      depositor_name: "Owner User",
      depositor_email: "owner@example.edu",
      publication_state: :published,
      identifier: "10.5555/IDB-9100001"
    )

    create(:datafile, dataset: dataset, peek_type: Datafile::PeekType::ALL_TEXT, peek_content: "full")
    create(:datafile, dataset: dataset, peek_type: Datafile::PeekType::PART_TEXT, peek_content: "truncated")

    archive_datafile = create(
      :datafile,
      dataset: dataset,
      attach_binary: false,
      peek_type: Datafile::PeekType::LISTING,
      peek_content: "archive summary"
    )
    archive_datafile.nested_items.create!(
      item_name: "folder",
      item_path: "folder",
      media_type: "inode/directory",
      is_directory: true
    )

    get dataset_path(dataset)

    expect(response).to have_http_status(:ok)
    expect(response.body).to include("View")
    expect(response.body).to include("View First Lines")
    expect(response.body).to include("List Contents")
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
