require 'sidekiq/api'

class ParseSbomWorker
  include Sidekiq::Worker
  sidekiq_options lock: :until_executed, lock_ttl: 1.day.to_i, unique_across_queues: true

  def self.available_slots(name = 'default')
    queue = Sidekiq::Queue.new(name)
    return 0 if queue.latency >= 1.hour

    [300 - queue.size, 0].max
  end

  def perform(version_id)
    version = Version.find_by(id: version_id)
    version.parse_sbom if version&.needs_sbom?
  end
end
