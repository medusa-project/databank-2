require "rails_helper"

RSpec.describe Doi::DataciteClient, type: :service do
  include ActiveSupport::Testing::TimeHelpers

  let(:dataset) { create(:dataset, title: "Published dataset", publisher: nil) }
  let(:doi) { "10.5072/example" }
  let(:dataset_url) { "https://databank.test/datasets/#{dataset.key}" }
  let(:http_response) { Net::HTTPCreated.new("1.1", "201", "Created") }
  let(:http) { instance_double(Net::HTTP) }
  let(:client) do
    described_class.new(
      api_base_url: "https://api.example.test",
      username: "user",
      password: "secret"
    )
  end

  before do
    dataset.creators.create!(name: "Ada Researcher")
    allow(Net::HTTP).to receive(:start).with("api.example.test", 443, use_ssl: true).and_yield(http)
    allow(http).to receive(:request) do |request|
      @request = request
      http_response
    end
  end

  it "registers a DOI with the expected request payload" do
    dataset.related_materials.create!(
      title: "Related article",
      uri: "https://doi.org/10.1000/example",
      uri_type: "DOI",
      datacite_list: "IsSupplementTo,IsCitedBy"
    )

    result = client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)

    expect(result).to be(true)
    expect(@request).to be_a(Net::HTTP::Post)
    expect(@request.path).to eq("/dois")
    expect(@request["Content-Type"]).to eq("application/vnd.api+json")
    expect(@request["Authorization"]).to eq("Basic #{Base64.strict_encode64('user:secret')}")

    payload = JSON.parse(@request.body)
    expect(payload.fetch("data").fetch("type")).to eq("dois")
    attributes = payload.fetch("data").fetch("attributes")
    expect(attributes).to include(
      "doi" => "10.5072/example",
      "event" => "publish",
      "url" => "https://databank.test/datasets/#{dataset.key}",
      "publisher" => "Illinois Data Bank"
    )
    expect(attributes.fetch("titles")).to eq([ { "title" => "Published dataset" } ])
    expect(attributes.fetch("creators")).to eq([ { "name" => "Ada Researcher" } ])
    expect(attributes.fetch("types")).to eq({ "resourceTypeGeneral" => "Dataset", "resourceType" => "Dataset" })
    expect(attributes.fetch("relatedIdentifiers")).to eq([
      {
        "relatedIdentifier" => "https://doi.org/10.1000/example",
        "relatedIdentifierType" => "DOI",
        "relationType" => "IsSupplementTo"
      },
      {
        "relatedIdentifier" => "https://doi.org/10.1000/example",
        "relatedIdentifierType" => "DOI",
        "relationType" => "IsCitedBy"
      }
    ])
  end

  it "uses the dataset published year when available" do
    dataset.update!(published_at: Time.zone.parse("2024-01-15 10:00:00"))

    client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)

    expect(JSON.parse(@request.body).dig("data", "attributes", "publicationYear")).to eq(2024)
  end

  it "includes structured descriptive metadata" do
    dataset.update!(description: "A dataset abstract", keywords: "research; data", license: "CCBY4",
                    release_date: Date.new(2025, 6, 1), dataset_version: "2")
    dataset.creators.first.update!(given_name: "Ada", family_name: "Researcher", email: "ada@illinois.edu",
                                   identifier: "0000-0001-2345-6789", identifier_scheme: "ORCID", is_contact: true)
    dataset.creators.create!(name: "Research Group", institution_name: "Research Group", type_of: Dataset::CREATOR_TYPE_INSTITUTION)
    dataset.contributors.create!(name: "Other Contact")
    dataset.funders.create!(name: "National Science Foundation", identifier: "10.13039/100000001",
                            identifier_scheme: "Crossref Funder ID", grant: "12345")

    client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)
    attributes = JSON.parse(@request.body).fetch("data").fetch("attributes")

    expect(attributes.fetch("creators")).to include(
      hash_including("name" => "Researcher, Ada", "nameType" => "Personal", "givenName" => "Ada", "familyName" => "Researcher",
                     "nameIdentifiers" => [ { "nameIdentifier" => "0000-0001-2345-6789", "nameIdentifierScheme" => "ORCID" } ],
                     "affiliation" => [ { "name" => "University of Illinois", "affiliationIdentifier" => "https://ror.org/047426m28", "affiliationIdentifierScheme" => "ROR" } ]),
      { "name" => "Research Group", "nameType" => "Organizational" }
    )
    expect(attributes.fetch("contributors").map { |contact| contact.fetch("name") }).to contain_exactly("Researcher, Ada", "Other Contact")
    expect(attributes).to include(
      "publicationYear" => 2025,
      "subjects" => [ { "subject" => "research" }, { "subject" => "data" } ],
      "dates" => [ { "date" => "2025-06-01", "dateType" => "Available" } ],
      "version" => "2",
      "rightsList" => [ { "rights" => "Creative Commons Attribution 4.0 International (CC BY 4.0)", "rightsUri" => "https://creativecommons.org/licenses/by/4.0/" } ],
      "descriptions" => [ { "description" => "A dataset abstract", "descriptionType" => "Abstract" } ],
      "fundingReferences" => [ { "funderName" => "National Science Foundation", "funderIdentifier" => "https://doi.org/10.13039/100000001", "funderIdentifierType" => "Crossref Funder ID", "awardNumber" => "12345" } ]
    )
  end

  it "uses the current year for an unpublished dataset" do
    travel_to(Time.zone.parse("2026-10-13 12:00:00")) do
      client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)

      expect(JSON.parse(@request.body).dig("data", "attributes", "publicationYear")).to eq(2026)
    end
  end

  it "omits materials without a URI and defaults identifier type to URL" do
    dataset.related_materials.create!(title: "Citation only")
    dataset.related_materials.create!(
      title: "Related website",
      uri: "https://example.test/article",
      datacite_list: "IsSupplementTo"
    )

    client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)

    expect(JSON.parse(@request.body).dig("data", "attributes", "relatedIdentifiers")).to eq([
      {
        "relatedIdentifier" => "https://example.test/article",
        "relatedIdentifierType" => "URL",
        "relationType" => "IsSupplementTo"
      }
    ])
  end

  it "registers embargoed metadata without exposing the original fields" do
    dataset.update!(embargo: Dataset::EMBARGO_METADATA, release_date: Date.current + 10.days)

    client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)
    attributes = JSON.parse(@request.body).fetch("data").fetch("attributes")

    expect(attributes).to include("event" => "register", "creators" => [ { "name" => "[Embargoed]" } ],
                                  "titles" => [ { "title" => "[Embargoed]" } ], "subjects" => [], "fundingReferences" => [],
                                  "relatedIdentifiers" => [], "rightsList" => [], "contributors" => [])
    expect(attributes.fetch("descriptions").first.fetch("description")).not_to include(dataset.description)
  end

  it "rejects a metadata embargo without a release date" do
    dataset.embargo = Dataset::EMBARGO_METADATA
    dataset.release_date = nil

    expect { client.register_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url) }
      .to raise_error(ArgumentError, /requires a release date/)
  end

  describe "#update_doi!" do
    let(:http_response) { Net::HTTPOK.new("1.1", "200", "OK") }

    it "updates metadata and publishes the existing DOI" do
      dataset.update!(publisher: "Custom Publisher", published_at: Time.zone.parse("2024-01-15 10:00:00"))
      dataset.related_materials.create!(
        title: "Related website",
        uri: "https://example.test/article",
        datacite_list: "IsCitedBy"
      )

      expect(client.update_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)).to be(true)
      expect(@request).to be_a(Net::HTTP::Put)
      expect(@request.path).to eq("/dois/#{doi}")
      expect(@request["Content-Type"]).to eq("application/vnd.api+json")
      expect(@request["Authorization"]).to eq("Basic #{Base64.strict_encode64('user:secret')}")
      expect(JSON.parse(@request.body)).to eq(
        "data" => {
          "id" => doi,
          "type" => "dois",
          "attributes" => {
            "event" => "publish",
            "url" => dataset_url,
            "creators" => [ { "name" => "Ada Researcher" } ],
            "titles" => [ { "title" => "Published dataset" } ],
            "publisher" => "Custom Publisher",
            "publicationYear" => 2024,
            "types" => { "resourceTypeGeneral" => "Dataset", "resourceType" => "Dataset" },
            "contributors" => [],
            "subjects" => [ { "subject" => "test,metadata" } ],
            "dates" => [],
            "version" => "1",
            "rightsList" => [ { "rights" => "CC0 1.0 Universal Public Domain Dedication (CC0 1.0)", "rightsUri" => "https://creativecommons.org/publicdomain/zero/1.0/" } ],
            "descriptions" => [ { "description" => "Dataset description", "descriptionType" => "Abstract" } ],
            "fundingReferences" => [],
            "relatedIdentifiers" => [
              {
                "relatedIdentifier" => "https://example.test/article",
                "relatedIdentifierType" => "URL",
                "relationType" => "IsCitedBy"
              }
            ]
          }
        }
      )
    end

    it "honors an explicit event and defaults unpublished metadata" do
      travel_to(Time.zone.parse("2026-10-13 12:00:00")) do
        client.update_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url, event: "register")

        expect(JSON.parse(@request.body).dig("data", "attributes")).to include(
          "event" => "register",
          "publisher" => "Illinois Data Bank",
          "publicationYear" => 2026,
          "relatedIdentifiers" => []
        )
      end
    end

    it "replaces sensitive metadata when the dataset is suppressed" do
      dataset.update!(hold_state: Dataset::HOLD_TEMP_METADATA)

      client.update_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url, event: nil)
      attributes = JSON.parse(@request.body).fetch("data").fetch("attributes")

      expect(attributes).not_to have_key("event")
      expect(attributes).to include("creators" => [ { "name" => "[Redacted]" } ], "titles" => [ { "title" => "[Redacted]" } ],
                                    "relatedIdentifiers" => [], "relatedItems" => [], "alternateIdentifiers" => [],
                                    "subjects" => [], "contributors" => [], "fundingReferences" => [], "rightsList" => [],
                                    "geoLocations" => [], "version" => nil, "language" => nil, "contentUrl" => [])
      expect(attributes.fetch("descriptions").first.fetch("description")).not_to include(dataset.description)
    end

    it "does not publish embargoed metadata when restoring a DOI" do
      dataset.update!(embargo: Dataset::EMBARGO_METADATA, release_date: Date.current + 10.days)

      client.update_doi!(dataset: dataset, doi: doi, dataset_url: dataset_url)
      attributes = JSON.parse(@request.body).fetch("data").fetch("attributes")

      expect(attributes).not_to have_key("event")
      expect(attributes.fetch("titles")).to eq([ { "title" => "[Embargoed]" } ])
    end
  end

  describe "#hide_doi!" do
    let(:http_response) { Net::HTTPOK.new("1.1", "200", "OK") }

    it "sends only the hide event for the existing DOI" do
      expect(client.hide_doi!(doi: doi)).to be(true)
      expect(@request).to be_a(Net::HTTP::Put)
      expect(@request.path).to eq("/dois/#{doi}")
      expect(@request["Content-Type"]).to eq("application/vnd.api+json")
      expect(@request["Authorization"]).to eq("Basic #{Base64.strict_encode64('user:secret')}")
      expect(JSON.parse(@request.body)).to eq(
        "data" => {
          "id" => doi,
          "type" => "dois",
          "attributes" => { "event" => "hide" }
        }
      )
    end
  end

  describe "#doi_state!" do
    it "reads the authenticated DOI state" do
      response = Net::HTTPOK.new("1.1", "200", "OK")
      response.instance_variable_set(:@read, true)
      response.instance_variable_set(:@body, '{"data":{"attributes":{"state":"registered"}}}')
      allow(http).to receive(:request).and_return(response)

      expect(client.doi_state!(doi: doi)).to eq("registered")
    end

    it "returns nil when the DOI does not exist" do
      allow(http).to receive(:request).and_return(Net::HTTPNotFound.new("1.1", "404", "Not Found"))

      expect(client.doi_state!(doi: doi)).to be_nil
    end
  end

  {
    register_doi!: "registration",
    update_doi!: "update",
    hide_doi!: "hide"
  }.each do |operation, action|
    describe "failures from #{operation}" do
      let(:arguments) do
        operation == :hide_doi! ? { doi: doi } : { dataset: dataset, doi: doi, dataset_url: dataset_url }
      end

      it "includes the HTTP status and response body in the error" do
        response = instance_double(Net::HTTPBadRequest, code: "400", body: "bad payload")
        allow(http).to receive(:request).and_return(response)

        expect do
          client.public_send(operation, **arguments)
        end.to raise_error(RuntimeError, "DataCite DOI #{action} failed (400): bad payload")
      end

      it "propagates transport failures" do
        allow(Net::HTTP).to receive(:start).and_raise(Net::OpenTimeout, "connection timed out")

        expect do
          client.public_send(operation, **arguments)
        end.to raise_error(Net::OpenTimeout, "connection timed out")
      end
    end
  end
end
