require "test_helper"

class SbomQueueTest < ActiveSupport::TestCase
  setup do
    Package.stubs(:syft_version).returns("current")
    @package = create(:package, :popular)
    @version = create(:version, package: @package, number: @package.latest_release_number)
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

end
