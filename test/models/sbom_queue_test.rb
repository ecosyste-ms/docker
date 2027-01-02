require "test_helper"
require "open3"

class SbomQueueTest < ActiveSupport::TestCase
  def sidekiq_capsules(scan: nil, sync: nil)
    env = { "SCAN_CONCURRENCY" => scan, "SYNC_CONCURRENCY" => sync }
    # Loading Sidekiq::CLI in the test process switches Sidekiq into server mode.
    output, error, status = Open3.capture3(env, RbConfig.ruby, "-rbundler/setup", "-e", <<~RUBY)
      require "sidekiq/cli"
      cli = Sidekiq::CLI.new
      cli.parse(["-C", "config/sidekiq.yml"])
      puts JSON.generate(cli.config.capsules.transform_values { |c| [c.concurrency, c.queues.tally] })
    RUBY
    assert status.success?, error
    JSON.parse(output)
  end

  test "metadata sync and weighted scans default to one thread each" do
    assert_equal({
      "default" => [1, { "popular" => 2, "default" => 1 }],
      "sync" => [1, { "sync" => 1 }]
    }, sidekiq_capsules)
  end

  test "scan and sync thread counts can be set independently" do
    capsules = sidekiq_capsules(scan: "2", sync: "3")
    assert_equal 2, capsules.fetch("default").first
    assert_equal 3, capsules.fetch("sync").first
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
    assert_equal "sync", SyncPackageWorker.jobs.last["queue"]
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
    Version.any_instance.expects(:parse_sbom).never
    ParseSbomWorker.new.perform(@version.id)
    travel 1.day do
      Version.any_instance.expects(:parse_sbom).once
      ParseSbomWorker.new.perform(@version.id)
    end
  end

  test "bulk sync invalidates only republished tags before a latest release sync" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(last_synced_at: 1.hour.ago, syft_version: "current", last_synced_error: "timeout")
    unchanged = create(:version, package: @package, number: "stable", published_at: nil,
                       syft_version: "current", last_synced_error: "timeout")
    published = 2.hours.ago.iso8601
    stub_request(:get, "#{@package.packages_api_url}/versions?page=1&per_page=100").to_return(body: [
      { number: @version.number, published_at: published },
      { number: unchanged.number, published_at: nil }
    ].to_json)
    stub_request(:get, "#{@package.packages_api_url}/versions?page=2&per_page=100").to_return(body: "[]")
    stub_request(:get, @package.packages_api_url).to_return(body: {
      latest_release_number: @version.number, latest_release_published_at: published
    }.to_json)

    @package.sync_all_versions
    assert_nil @version.reload.syft_version
    assert_nil @version.last_synced_error
    assert_equal "current", unchanged.reload.syft_version
    assert_equal "timeout", unchanged.last_synced_error
    ParseSbomWorker.expects(:perform_async).with(@version.id)
    SyncPackageWorker.new.perform(@package.id)
  end

  test "a scan completed after the version lookup is invalidated on republication" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @package.versions.stubs(:find_or_create_by!).returns(@version)
    Version.where(id: @version.id).update_all(syft_version: "current", last_synced_at: 1.hour.ago)
    stub_request(:get, @package.packages_api_url).to_return(body: {
      latest_release_number: @version.number, latest_release_published_at: 2.hours.ago.iso8601
    }.to_json)
    @package.sync
    assert_nil @version.reload.syft_version
    assert @version.needs_sbom?
  ensure
    ParseSbomWorker.clear
  end

  test "bulk parsing queues a republished tag that already has an SBOM" do
    @version.create_sbom_record!(data: { artifacts: [] })
    @version.update!(syft_version: "current", last_synced_at: 1.hour.ago)
    stub_request(:get, "#{@package.packages_api_url}/versions?page=1&per_page=100").to_return(body: [
      { number: @version.number, published_at: 2.hours.ago.iso8601 }
    ].to_json)
    stub_request(:get, "#{@package.packages_api_url}/versions?page=2&per_page=100").to_return(body: "[]")
    ParseSbomWorker.expects(:perform_async).with(@version.id)
    @package.sync_all_versions(parse_sbom: true)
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
    assert_equal "default", ParseSbomWorker.jobs.last["queue"]
  ensure
    ParseSbomWorker.clear
  end
end
