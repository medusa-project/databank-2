module Doi
  class SuppressionService
    def initialize(dataset, logger: Rails.logger)
      @dataset = dataset
      @logger = logger
    end

    def suppress_metadata
      return true if @dataset.identifier.blank?
      return true unless datacite_enabled?

      state = datacite_client.doi_state!(doi: @dataset.identifier)
      raise "DOI not found at DataCite" unless state

      datacite_client.update_doi!(
        dataset: @dataset,
        doi: @dataset.identifier,
        dataset_url: dataset_url,
        event: nil
      )
      if @dataset.hold_state_mode == Dataset::HOLD_PERM_METADATA && state == "findable"
        datacite_client.hide_doi!(doi: @dataset.identifier)
      end
      true
    rescue StandardError => e
      @logger.warn("Doi::SuppressionService suppress_metadata failed for #{@dataset.key}: #{e.class}: #{e.message}")
      false
    end

    def unsuppress_metadata
      return true if @dataset.identifier.blank?
      return true unless datacite_enabled?

      state = datacite_client.doi_state!(doi: @dataset.identifier)
      raise "DOI not found at DataCite" unless state

      datacite_client.update_doi!(
        dataset: @dataset,
        doi: @dataset.identifier,
        dataset_url: dataset_url,
        event: state == "findable" ? nil : "publish"
      )
      true
    rescue StandardError => e
      @logger.warn("Doi::SuppressionService unsuppress_metadata failed for #{@dataset.key}: #{e.class}: #{e.message}")
      false
    end

    private

    def datacite_client
      @datacite_client ||= DataciteClient.new(
        api_base_url: IdbConfig.fetch(:doi, :api_base_url),
        username: IdbConfig.fetch(:doi, :username),
        password: IdbConfig.fetch(:doi, :password)
      )
    end

    def datacite_enabled?
      %i[api_base_url username password].all? { |key| IdbConfig.fetch(:doi, key).present? }
    end

    def dataset_url
      root = IdbConfig.fetch(:app, :url, default: "http://127.0.0.1:3000")
      "#{root}/datasets/#{@dataset.key}"
    end
  end
end
