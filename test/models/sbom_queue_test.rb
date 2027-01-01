require "test_helper"
require "sidekiq/capsule"

class SbomQueueTest < ActiveSupport::TestCase
  test "Sidekiq polls both scan queues without strict priority" do
    config = YAML.load_file(Rails.root.join("config/sidekiq.yml"), permitted_classes: [Symbol])
    capsule = Sidekiq::Config.new.default_capsule
    capsule.queues = config.fetch(:queues)
    assert_equal :weighted, capsule.mode
    assert_includes capsule.queues, "default"
    assert_includes capsule.queues, "popular"
  end

  setup do
    @queue = stub(size: 0, latency: 0)
    Sidekiq::Queue.stubs(:new).with("default").returns(@queue)
    Sidekiq::Queue.stubs(:new).with("popular").returns(@queue)
    Sidekiq::Queue.stubs(:new).with("sync").returns(stub(size: 0))
    Package.stubs(:syft_version).returns("current")
    @package = create(:package, :popular)
    @version = create(:version, package: @package, number: @package.latest_release_number)
  end

  test "old scans pause the cursor and backfill but metadata still refreshes" do
    @queue.stubs(:latency).returns(1.hour.to_i)
    REDIS.expects(:get).never
    ParseSbomWorker.expects(:perform_async).never
    stub_request(:get, @package.packages_api_url).to_return(body: {
      description: "Fresh metadata", latest_release_number: "2.0"
    }.to_json)

    Package.sync_popular
    Package.resync_outdated
    assert_equal [@package.id], SyncPackageWorker.jobs.last["args"]
    SyncPackageWorker.drain
    assert_equal "Fresh metadata", @package.reload.description
    assert_equal "2.0", @package.latest_release_number
    Package.ensure_popular_have_sboms
  ensure
    SyncPackageWorker.clear
  end

  test "resync subtracts queued metadata jobs independently of scans" do
    @queue.stubs(:size).returns(76_000)
    Sidekiq::Queue.stubs(:new).with("sync").returns(stub(size: 299))
    @package.update!(last_synced_at: 2.days.ago)
    create(:package, last_synced_at: 1.day.ago)
    SyncPackageWorker.expects(:perform_async).with(@package.id).once
    Package.resync_outdated
  end

  test "backfill finds an eligible release beyond a thousand missing or failed releases" do
    ids = Package.insert_all!(1000.times.map do |i|
      { name: "unavailable-#{i}", downloads: @package.downloads + 1, latest_release_number: "latest" }
    end, returning: %w[id]).rows.flatten
    Version.insert_all!(ids.take(500).map do |id|
      { package_id: id, number: "latest", last_synced_at: 2.hours.ago, last_synced_error: "failed" }
    end)
    ParseSbomWorker.expects(:perform_async).with(@version.id).returns("jid")
    result = Package.ensure_popular_have_sboms(limit: 1)
    assert_equal 1, result[:total_processed]
    assert_equal 1, result[:enqueued_for_parsing]
  end

  test "backfill only fills remaining space and counts accepted jobs" do
    @queue.stubs(:size).returns(299)
    other = create(:package, downloads: 1)
    create(:version, package: other, number: other.latest_release_number)
    ParseSbomWorker.expects(:perform_async).with(@version.id).returns("jid")
    result = Package.ensure_popular_have_sboms(limit: 150)
    assert_equal 1, result[:total_processed]
    assert_equal 1, result[:enqueued_for_parsing]
  end

  test "backfill moves past failures and duplicate jobs to the next eligible image" do
    @version.update!(last_synced_at: 1.hour.ago, last_synced_error: "timeout")
    other = create(:package, downloads: 50)
    duplicate = create(:version, package: other, number: other.latest_release_number)
    eligible = create(:version, package: create(:package, downloads: 10, latest_release_number: nil))
    ParseSbomWorker.expects(:perform_async).with(duplicate.id).returns(nil)
    ParseSbomWorker.expects(:perform_async).with(eligible.id).returns("jid")
    result = Package.ensure_popular_have_sboms(limit: 1)
    assert_equal 1, result[:enqueued_for_parsing]
  end

  test "popular scans can run while the default queue is backed up" do
    @queue.stubs(:size).returns(76_000)
    Sidekiq::Queue.stubs(:new).with("popular").returns(stub(size: 0, latency: 0))
    REDIS.stubs(:get).returns(nil)
    REDIS.expects(:set).with("sync_popular_cursor", "2026-12-31T12:00:00Z")
    stub_request(:get, %r{/packages\?.*sort=updated_at}).to_return(body: [
      { name: @package.name, downloads: 100, updated_at: "2026-12-31T12:00:00Z" }
    ].to_json)
    stub_request(:get, @package.packages_api_url).to_return(body: { latest_release_number: @version.number }.to_json)
    Package.sync_popular
    job = ParseSbomWorker.jobs.last
    assert_equal "popular", job["queue"]
    assert_equal [@version.id], job["args"]
  ensure
    ParseSbomWorker.clear
  end

  test "a queued duplicate skips an existing current scan" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(last_synced_at: 1.hour.ago, syft_version: "current")
    Open3.expects(:capture2).never
    ParseSbomWorker.new.perform(@version.id)
  end

  test "a scan finishing after a tag changed cannot mark the new publication current" do
    output = { descriptor: { version: "current" }, artifacts: [] }.to_json
    Open3.expects(:capture2).with do
      @version.update!(published_at: 2.hours.ago)
      true
    end.returns([output, stub(exitstatus: 0, success?: true)])
    ParseSbomWorker.new.perform(@version.id)
    assert_nil @version.reload.last_synced_at
    assert_not @version.has_sbom?
  end

  test "a failed scan of the old publication does not delay its replacement" do
    Open3.expects(:capture2).with do
      @version.update!(published_at: 2.hours.ago)
      true
    end.returns(["", stub(exitstatus: 1, success?: false)])
    ParseSbomWorker.new.perform(@version.id)
    assert_nil @version.reload.last_synced_error
    assert @version.needs_sbom?
  end

  test "a tag without a publication date is checked again after one day" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(published_at: nil, last_synced_at: 1.hour.ago, syft_version: "current")
    refute @version.needs_sbom?
    travel 1.day do
      assert @version.needs_sbom?
    end
  end

  test "a Syft upgrade makes an otherwise current scan eligible" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(last_synced_at: 1.hour.ago, syft_version: "previous")
    assert @version.needs_sbom?
  end

  test "failed scans back off for a day even when duplicates are waiting" do
    @version.update!(last_synced_at: 1.hour.ago, last_synced_error: "timeout")
    ParseSbomWorker.expects(:perform_async).never
    Package.ensure_popular_have_sboms
    Version.any_instance.expects(:parse_sbom).once
    ParseSbomWorker.new.perform(@version.id)
    travel 1.day do
      ParseSbomWorker.new.perform(@version.id)
    end
  end

  test "a changed publication date before the last scan still invalidates the scan" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(last_synced_at: 1.hour.ago, syft_version: "current")
    request = stub_request(:get, @package.packages_api_url).to_return(body: {
      latest_release_number: @version.number, latest_release_published_at: 2.hours.ago.iso8601
    }.to_json)
    ParseSbomWorker.expects(:perform_async).with(@version.id)
    SyncPackageWorker.new.perform(@package.id)
    assert_requested request, times: 1
    Version.any_instance.expects(:parse_sbom).once
    ParseSbomWorker.new.perform(@version.id)
  end

  test "a republished tag stays due across a backlog and an unchanged metadata refresh" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(last_synced_at: 1.hour.ago, syft_version: "current")
    stub_request(:get, @package.packages_api_url).to_return(body: {
      latest_release_number: @version.number, latest_release_published_at: 2.hours.ago.iso8601
    }.to_json)
    @queue.stubs(:size).returns(300)
    SyncPackageWorker.new.perform(@package.id)
    assert_empty ParseSbomWorker.jobs
    assert @version.reload.has_sbom?
    @queue.stubs(:size).returns(0)
    SyncPackageWorker.new.perform(@package.id)
    assert_equal [@version.id], ParseSbomWorker.jobs.last["args"]
  ensure
    ParseSbomWorker.clear
  end
end
