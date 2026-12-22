module Doi
  class ReleaseMetadataEmbargoJob < ApplicationJob
    self.queue_adapter = :solid_queue unless Rails.env.test?
    queue_as :default
    retry_on StandardError, wait: :polynomially_longer, attempts: 5

    def self.schedule_for(dataset:)
      return unless dataset.published? && dataset.metadata_embargoed? && dataset.release_date.present?

      release_time = [ dataset.release_date.in_time_zone.beginning_of_day, Time.current ].max
      set(wait_until: release_time).perform_later(dataset.id)
    end

    def perform(dataset_id)
      dataset = Dataset.find_by(id: dataset_id)
      return unless dataset&.published? && dataset.metadata_embargoed? && dataset.identifier.present?
      return if dataset.hold_blocks_public_metadata?
      return self.class.schedule_for(dataset: dataset) unless dataset.embargo_released?

      raise "DataCite metadata release failed for #{dataset.key}" unless Doi::SuppressionService.new(dataset).unsuppress_metadata
    end
  end
end