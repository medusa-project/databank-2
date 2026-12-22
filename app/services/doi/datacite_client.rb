require "base64"
require "json"
require "net/http"
require "uri"

module Doi
  class DataciteClient
    def initialize(api_base_url:, username:, password:)
      @api_base_url = api_base_url
      @username = username
      @password = password
    end

    def register_doi!(dataset:, doi:, dataset_url:)
      uri = URI.parse("#{@api_base_url}/dois")

      request = Net::HTTP::Post.new(uri)
      request["Content-Type"] = "application/vnd.api+json"
      request["Authorization"] = "Basic #{Base64.strict_encode64("#{@username}:#{@password}")}"
      request.body = registration_payload(dataset: dataset, doi: doi, dataset_url: dataset_url).to_json

      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https") do |http|
        http.request(request)
      end

      return true if response.is_a?(Net::HTTPSuccess)

      raise "DataCite DOI registration failed (#{response.code}): #{response.body}"
    end

    def update_doi!(dataset:, doi:, dataset_url:, event: "publish")
      uri = URI.parse("#{@api_base_url}/dois/#{doi}")

      request = Net::HTTP::Put.new(uri)
      request["Content-Type"] = "application/vnd.api+json"
      request["Authorization"] = "Basic #{Base64.strict_encode64("#{@username}:#{@password}")}"
      request.body = update_payload(dataset: dataset, doi: doi, dataset_url: dataset_url, event: event).to_json

      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https") do |http|
        http.request(request)
      end

      return true if response.is_a?(Net::HTTPSuccess)

      raise "DataCite DOI update failed (#{response.code}): #{response.body}"
    end

    def hide_doi!(doi:)
      uri = URI.parse("#{@api_base_url}/dois/#{doi}")

      request = Net::HTTP::Put.new(uri)
      request["Content-Type"] = "application/vnd.api+json"
      request["Authorization"] = "Basic #{Base64.strict_encode64("#{@username}:#{@password}")}"
      request.body = hide_payload(doi: doi).to_json

      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https") do |http|
        http.request(request)
      end

      return true if response.is_a?(Net::HTTPSuccess)

      raise "DataCite DOI hide failed (#{response.code}): #{response.body}"
    end

    def doi_state!(doi:)
      uri = URI.parse("#{@api_base_url}/dois/#{doi}")
      request = Net::HTTP::Get.new(uri)
      request.basic_auth(@username, @password)

      response = Net::HTTP.start(uri.hostname, uri.port, use_ssl: uri.scheme == "https") do |http|
        http.request(request)
      end

      return nil if response.is_a?(Net::HTTPNotFound)
      raise "DataCite DOI lookup failed (#{response.code}): #{response.body}" unless response.is_a?(Net::HTTPSuccess)

      JSON.parse(response.body).fetch("data").fetch("attributes").fetch("state")
    end

    private

    def registration_payload(dataset:, doi:, dataset_url:)
      {
        data: {
          type: "dois",
          attributes: metadata_attributes(dataset).merge(
            doi: doi,
            event: metadata_embargo_active?(dataset) ? "register" : "publish",
            url: dataset_url
          )
        }
      }
    end

    def update_payload(dataset:, doi:, dataset_url:, event:)
      event = nil if event == "publish" && metadata_embargo_active?(dataset)
      attributes = metadata_attributes(dataset).merge(url: dataset_url)
      attributes[:event] = event if event.present?

      {
        data: {
          id: doi,
          type: "dois",
          attributes: attributes
        }
      }
    end

    def metadata_attributes(dataset)
      if [ Dataset::HOLD_TEMP_METADATA, Dataset::HOLD_PERM_METADATA ].include?(dataset.hold_state_mode)
        return restricted_metadata(dataset, label: "Redacted")
      end
      return restricted_metadata(dataset, label: "Embargoed") if metadata_embargo_active?(dataset)

      {
        creators: creators(dataset),
        titles: [ { title: dataset.title } ],
        publisher: dataset.publisher.presence || "Illinois Data Bank",
        publicationYear: dataset.release_date&.year || (dataset.published_at || Time.current).year,
        types: { resourceTypeGeneral: "Dataset", resourceType: "Dataset" },
        contributors: contributors(dataset),
        subjects: dataset.keywords.to_s.split(";").map(&:strip).reject(&:blank?).map { |keyword| { subject: keyword } },
        dates: dataset.release_date ? [ { date: dataset.release_date.iso8601, dateType: "Available" } ] : [],
        version: dataset.dataset_version.presence || "1",
        rightsList: rights_list(dataset),
        descriptions: dataset.description.present? ? [ { description: dataset.description, descriptionType: "Abstract" } ] : [],
        fundingReferences: funding_references(dataset),
        relatedIdentifiers: related_identifiers(dataset)
      }
    end

    def metadata_embargo_active?(dataset)
      return false unless dataset.metadata_embargoed?

      raise ArgumentError, "Metadata embargo requires a release date" if dataset.release_date.blank?

      !dataset.embargo_released?
    end

    def restricted_metadata(dataset, label:)
      description = if label == "Embargoed"
        "This dataset will be available #{dataset.release_date.iso8601}. Contact us for more information. https://databank.illinois.edu/contact"
      else
        "Removed by Illinois Data Bank curators. Contact us for more information. https://databank.illinois.edu/contact"
      end
      dates = []
      dates << { date: dataset.release_date.iso8601, dateType: "Available" } if dataset.release_date.present?
      dates << { date: (dataset.tombstone_date || Date.current).iso8601, dateType: "Withdrawn" } if label == "Redacted"

      {
        creators: [ { name: "[#{label}]" } ],
        titles: [ { title: "[#{label}]" } ],
        publisher: dataset.publisher.presence || "Illinois Data Bank",
        publicationYear: dataset.release_date&.year || (dataset.published_at || Time.current).year,
        types: { resourceTypeGeneral: "Dataset", resourceType: "Dataset" },
        contributors: [], subjects: [], dates: dates, version: nil, rightsList: [],
        descriptions: [ { description: description, descriptionType: "Other" } ],
        fundingReferences: [], relatedIdentifiers: [], alternateIdentifiers: [], relatedItems: [],
        sizes: [], formats: [], geoLocations: [], language: nil, contentUrl: []
      }
    end

    def hide_payload(doi:)
      {
        data: {
          id: doi,
          type: "dois",
          attributes: {
            event: "hide"
          }
        }
      }
    end

    def creators(dataset)
      dataset.creators.map { |creator| person_metadata(creator) }
    end

    def contributors(dataset)
      contacts = dataset.creators.select(&:contact_selected?) + dataset.contributors.to_a
      contacts.map { |contact| person_metadata(contact).merge(contributorType: "ContactPerson") }
    end

    def person_metadata(person)
      organizational = person.institution_name.present? || person.type_of == Dataset::CREATOR_TYPE_INSTITUTION
      name = if organizational
        person.institution_name.presence || person.name
      elsif person.family_name.present?
        [ person.family_name, person.given_name.presence ].compact.join(", ")
      else
        person.name
      end
      metadata = { name: name }
      metadata[:nameType] = organizational ? "Organizational" : "Personal" if organizational || person.given_name.present? || person.family_name.present?
      metadata[:givenName] = person.given_name if !organizational && person.given_name.present?
      metadata[:familyName] = person.family_name if !organizational && person.family_name.present?
      if person.identifier.present?
        scheme = person.identifier_scheme.presence || "ORCID"
        metadata[:nameIdentifiers] = [ { nameIdentifier: person.identifier, nameIdentifierScheme: scheme } ]
      end
      if !organizational && person.email.to_s.downcase.end_with?("@illinois.edu")
        metadata[:affiliation] = [ { name: "University of Illinois", affiliationIdentifier: "https://ror.org/047426m28", affiliationIdentifierScheme: "ROR" } ]
      end
      metadata
    end

    def funding_references(dataset)
      dataset.funders.map do |funder|
        reference = { funderName: funder.name }
        if funder.identifier.present?
          scheme = funder.identifier_scheme.presence || "Crossref Funder ID"
          identifier = funder.identifier
          identifier = "https://doi.org/#{identifier}" if scheme == "Crossref Funder ID" && !identifier.start_with?("http://", "https://")
          reference.merge!(funderIdentifier: identifier, funderIdentifierType: scheme)
        end
        reference[:awardNumber] = funder.grant.presence || funder.award_number if funder.grant.present? || funder.award_number.present?
        reference
      end
    end

    def rights_list(dataset)
      case dataset.license
      when "CC01", "CC0"
        [ { rights: "CC0 1.0 Universal Public Domain Dedication (CC0 1.0)", rightsUri: "https://creativecommons.org/publicdomain/zero/1.0/" } ]
      when "CCBY4", "CC-BY-4.0"
        [ { rights: "Creative Commons Attribution 4.0 International (CC BY 4.0)", rightsUri: "https://creativecommons.org/licenses/by/4.0/" } ]
      when "license.txt"
        [ { rights: "See license.txt in dataset" } ]
      else
        []
      end
    end

    def related_identifiers(dataset)
      identifiers = []

      dataset.related_materials.each do |material|
        next if material.uri.blank?

        material.relation_types.each do |relation_type|
          identifiers << {
            relatedIdentifier: material.uri,
            relatedIdentifierType: material.uri_type.presence || "URL",
            relationType: relation_type
          }
        end
      end

      identifiers
    end
  end
end
