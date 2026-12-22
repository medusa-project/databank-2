module Doi
  class IdentifierService
    def initialize(dataset)
      @dataset = dataset
    end

    def mint_for_publish!(require_success: false)
      existing_doi = @dataset.identifier.present?
      doi = @dataset.identifier.presence || @dataset.generate_doi
      return doi unless datacite_enabled?

      if existing_doi
        state = datacite_client.doi_state!(doi: doi)
        embargoed = @dataset.metadata_embargoed? && !@dataset.embargo_released?
        event = if embargoed
          "register" unless %w[findable registered].include?(state)
        else
          "publish" unless state == "findable"
        end
        datacite_client.update_doi!(
          dataset: @dataset, doi: doi, dataset_url: dataset_url, event: event
        )
        datacite_client.hide_doi!(doi: doi) if embargoed && state == "findable"
      else
        register_with_datacite!(doi)
      end
      doi
    rescue StandardError => e
      raise e if require_success || datacite_strict?

      Rails.logger.warn("DataCite registration skipped: #{e.message}")
      doi
    end

    private

    def register_with_datacite!(doi)
      datacite_client.register_doi!(
        dataset: @dataset,
        doi: doi,
        dataset_url: dataset_url
      )
    end

    def dataset_url
      root = IdbConfig.fetch(:app, :url, default: "http://127.0.0.1:3000")
      "#{root}/datasets/#{@dataset.key}"
    end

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

    def datacite_strict?
      IdbConfig.fetch(:doi, :strict, default: "false").to_s.casecmp("true").zero?
    end
  end
end
