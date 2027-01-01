class Package < ApplicationRecord
  def self.sortable_columns
    {
      'last_synced_at' => 'last_synced_at',
      'downloads' => 'downloads',
      'name' => 'name',
      'created_at' => 'created_at',
      'updated_at' => 'updated_at',
      'versions_count' => 'versions_count',
      'dependencies_count' => 'dependencies_count',
    }
  end

  validates :name, presence: true, uniqueness: true

  has_many :versions, dependent: :delete_all
  has_many :dependencies, dependent: :delete_all

  scope :active, -> { where(status: nil) }
  scope :created_after, ->(time) { where('created_at >= ?', time) }
  scope :updated_after, ->(time) { where('updated_at >= ?', time) }

  def to_s
    name
  end

  def to_param
    name
  end

  def sync(all_versions: false, sbom_queue: nil)
    response = Faraday.get(packages_api_url) do |req|
      req.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    return unless response.success?
    json = JSON.parse(response.body)
    self.update(
      versions_count: versions.count,
      description: json["description"],
      downloads: json["downloads"],
      repository_url: json["repository_url"],
      last_synced_at: Time.now,
      status: json["status"]
    )

    if all_versions
      sync_all_versions
    else
      sync_latest_release(json, sbom_queue)
    end
  end

  def sync_async
    SyncPackageWorker.perform_async(self.id)
  end

  def self.sync_popular
    return if ParseSbomWorker.available_slots('popular') < 100

    cursor = REDIS.get('sync_popular_cursor') || '1970-01-01T00:00:00Z'
    url = "https://packages.ecosyste.ms/api/v1/registries/hub.docker.com/packages?sort=updated_at&order=asc&updated_after=#{CGI.escape(cursor)}&per_page=100&compact=true"
    response = Faraday.get(url) do |req|
      req.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
    end
    return unless response.success?
    json = JSON.parse(response.body)
    return if json.empty?
    json.each do |package|
      next if package['status'].present?
      next if package['downloads'].to_i.zero?
      p = Package.find_or_create_by(name: package["name"])
      p.update({
        description: package["description"],
        downloads: package["downloads"],
        repository_url: package["repository_url"]
      })
      p.sync(sbom_queue: 'popular') rescue nil
    end
    next_cursor = json.last['updated_at']
    next_cursor = (Time.iso8601(cursor) + 0.001).utc.iso8601(3) if next_cursor == cursor
    REDIS.set('sync_popular_cursor', next_cursor)
  end

  def self.resync_outdated
    available = 300 - Sidekiq::Queue.new('sync').size
    return if available <= 0

    active.order('last_synced_at ASC').limit(available).each(&:sync_async)
  end

  def packages_api_url
    "https://packages.ecosyste.ms/api/v1/registries/hub.docker.com/packages/#{name}"
  end

  def packages_html_url
    "https://packages.ecosyste.ms/registries/hub.docker.com/packages/#{name}"
  end

  def latest_release
    versions.order('published_at DESC nulls last, created_at desc').first
  end

  def sync_latest_release(json, sbom_queue)
    number = json["latest_release_number"] || "latest"
    published_at = json["latest_release_published_at"]

    version = versions.find_or_create_by!(number: number)
    version.with_lock do
      version.published_at = published_at
      if version.will_save_change_to_published_at?
        version.update!(syft_version: nil, last_synced_error: nil)
      end
    end
    version.parse_sbom_async(queue: sbom_queue) if sbom_queue || ParseSbomWorker.available_slots.positive?

    self.update(
      latest_release_number: number,
      latest_release_published_at: published_at,
      last_synced_at: Time.now
    )
  end

  def sync_all_versions(limit: 100, parse_sbom: false)
    page = 1
    version_ids_to_parse = []

    loop do
      url = "#{packages_api_url}/versions?page=#{page}&per_page=#{limit}"
      response = Faraday.get(url) do |req|
        req.headers['X-API-Key'] = ENV['ECOSYSTEMS_API_KEY'] if ENV['ECOSYSTEMS_API_KEY']
      end

      break unless response.success?

      versions_data = JSON.parse(response.body)
      break if versions_data.empty?

      # Prepare data for upsert
      now = Time.current
      version_records = versions_data.map do |version_data|
        {
          package_id: id,
          number: version_data['number'],
          published_at: version_data['published_at'],
          created_at: now,
          updated_at: now
        }
      end

      # Upsert all versions in a single query
      Version.upsert_all(
        version_records,
        unique_by: [:package_id, :number],
        on_duplicate: Arel.sql(<<~SQL)
          published_at = EXCLUDED.published_at, updated_at = EXCLUDED.updated_at,
          syft_version = NULL, last_synced_error = NULL
          WHERE versions.published_at IS DISTINCT FROM EXCLUDED.published_at
        SQL
      )

      # If parse_sbom is requested, find versions that need parsing
      if parse_sbom
        version_numbers = versions_data.map { |v| v['number'] }
        versions_needing_sbom = versions.where(number: version_numbers)
                                        .left_joins(:sbom_record)
                                        .where('sboms.id IS NULL OR versions.syft_version IS DISTINCT FROM ?', Package.syft_version)

        version_ids_to_parse.concat(versions_needing_sbom.pluck(:id))
      end

      page += 1
    end

    # Update versions_count since upsert_all bypasses counter_culture
    update_column(:versions_count, versions.count)

    # Queue SBOM parsing jobs if requested
    if parse_sbom && version_ids_to_parse.any?
      version_ids_to_parse.each do |version_id|
        ParseSbomWorker.perform_async(version_id)
      end
    end
  end

  def self.syft_version
    @syft_version ||= `syft --version`.strip.split(' ').last
  end

  def self.popular_sbom_candidates
    Version.joins(:package)
           .merge(active.where(has_sbom: false).where.not(downloads: nil))
           .where(<<~SQL)
             versions.number = packages.latest_release_number OR
             (NULLIF(packages.latest_release_number, '') IS NULL AND versions.id = (
               SELECT MIN(v.id) FROM versions v WHERE v.package_id = packages.id
             ))
           SQL
           .where(<<~SQL, 1.day.ago)
             versions.last_synced_error IS NULL OR versions.last_synced_at IS NULL OR
             versions.last_synced_at < ? OR versions.published_at > versions.last_synced_at
           SQL
           .order("packages.downloads DESC, packages.id ASC").limit(1000)
  end

  def self.ensure_popular_have_sboms(limit: 1000)
    processed = 0
    enqueued = 0

    available = [limit, ParseSbomWorker.available_slots].compact.min
    candidates = available.positive? ? popular_sbom_candidates : []
    candidates.each do |version|
      processed += 1
      if version.parse_sbom_async
        enqueued += 1
        break if enqueued >= available
      end
    end

    puts "Processed: #{processed}, Enqueued: #{enqueued}"
    {
      total_processed: processed,
      enqueued_for_parsing: enqueued
    }
  end
end
