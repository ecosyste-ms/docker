require "test_helper"

class PackageUsagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    Ecosystem.destroy_all

    @npm = create(:ecosystem, :npm)
    @maven = create(:ecosystem, :maven)
    @gem = create(:ecosystem, :gem)
  end

  test "dependent images reuse dependency results but show current package details" do
    Rails.stubs(:cache).returns(ActiveSupport::Cache::MemoryStore.new)
    usage = create(:package_usage, name: "express")
    image = create(:package, name: "library/node")
    version = create(:version, package: image)
    dependency = create(:dependency, :express, package: image, version: version,
                        purl: "pkg:npm/express@4.18.2?arch=amd64")
    path = package_usage_path(usage.ecosystem, usage.name)

    get path
    assert_response :success
    assert_includes response.body, "arch: amd64"
    image.update!(description: "New image description")
    dependency.update!(requirements: "4.19.0")
    assert_no_queries_match(/FROM "dependencies"/) { get path }
    assert_includes response.body, "New image description"
    assert_includes response.body, "version: 4.18.2"

    travel 16.minutes do
      get path
      assert_includes response.body, "version: 4.19.0"
    end
  end

  context "GET #index" do
    should "return successful response" do
      get package_usages_path

      assert_response :success
    end

    should "load ecosystems from cache table" do
      get package_usages_path

      assert_response :success
      ecosystems = assigns(:ecosystems)
      assert_equal 3, ecosystems.length
    end

    should "order ecosystems by packages_count descending" do
      get package_usages_path

      ecosystems = assigns(:ecosystems)
      assert_equal 'npm', ecosystems[0][:ecosystem]
      assert_equal 'maven', ecosystems[1][:ecosystem]
      assert_equal 'gem', ecosystems[2][:ecosystem]
    end

    should "include packages count and total downloads" do
      get package_usages_path

      ecosystems = assigns(:ecosystems)
      npm_data = ecosystems.find { |e| e[:ecosystem] == 'npm' }

      assert_equal 1000, npm_data[:count]
      assert_equal 5000000, npm_data[:downloads]
    end

    should "set cache headers" do
      get package_usages_path

      assert_response :success
      assert_includes response.headers['Cache-Control'], 'max-age=86400'
      assert_includes response.headers['Cache-Control'], 'public'
    end

    should "sort by name ascending" do
      get package_usages_path(sort: 'name', order: 'asc')

      ecosystems = assigns(:ecosystems)
      assert_equal 'gem', ecosystems[0][:ecosystem]
      assert_equal 'maven', ecosystems[1][:ecosystem]
      assert_equal 'npm', ecosystems[2][:ecosystem]
    end

    should "sort by total_downloads descending" do
      get package_usages_path(sort: 'total_downloads', order: 'desc')

      ecosystems = assigns(:ecosystems)
      assert_equal 'npm', ecosystems[0][:ecosystem]
      assert_equal 5000000, ecosystems[0][:downloads]
    end

    should "ignore invalid sort parameters" do
      get package_usages_path(sort: 'invalid', order: 'desc')

      assert_response :success
      ecosystems = assigns(:ecosystems)
      assert_equal 'npm', ecosystems[0][:ecosystem]
    end
  end
end
