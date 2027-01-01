class ParseSbomWorker
  include Sidekiq::Worker
  sidekiq_options lock: :until_executed, lock_expiration: 20.minutes.to_i

  def perform(version_id)
    version = Version.find_by(id: version_id)
    version.parse_sbom if version&.needs_sbom?
  end
end
