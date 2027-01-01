require "test_helper"

class PackageUsagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    Ecosystem.destroy_all

    @npm = create(:ecosystem, :npm)
    @maven = create(:ecosystem, :maven)
    @gem = create(:ecosystem, :gem)
  end

  test "dependent images reuse dependency results but show current package details" do
    travel_to Time.zone.local(2026, 12, 1, 10, 8)
    usage = create(:package_usage, name: "express")
    image = create(:package, name: "library/node")
    version = create(:version, package: image)
    dependency = create(:dependency, :express, package: image, version: version,
                        purl: "pkg:npm/express@4.18.2?arch=amd64")
    path = package_usage_path(usage.ecosystem, usage.name)

    get path
    assert_response :success
    assert_includes response.body, "arch: amd64"
    etag = response.headers.fetch("ETag")
    modified = response.headers.fetch("Last-Modified")
    assert_no_queries_match(/FROM "(dependencies|packages)"/) do
      get path, headers: { "If-None-Match" => etag }
    end
    assert_response :not_modified
    image.update!(description: "New image description")
    dependency.update!(requirements: "4.19.0")
    assert_no_queries_match(/FROM "dependencies"/) { get path }
    assert_includes response.body, "New image description"
    assert_includes response.body, "version: 4.18.2"

    travel 8.minutes
    get path, headers: { "If-None-Match" => etag }
    assert_response :success
    assert_includes response.body, "version: 4.19.0"
    get path, headers: { "If-Modified-Since" => modified }
    assert_response :success
  end

  test "updated counts refresh both the page and the cached images without a timestamp change" do
    usage = create(:package_usage, name: "express")
    path = package_usage_path(usage.ecosystem, usage.name)
    get path
    etag = response.headers.fetch("ETag")
    image = create(:package, name: "library/node")
    create(:dependency, :express, package: image, version: create(:version, package: image))
    usage.update_counts

    get path, headers: { "If-None-Match" => etag }
    assert_response :success
    assert_select ".card-title a", text: image.name
  end

  test "group requirements by image and skip deleted images on cache hits" do
    usage = create(:package_usage, name: "express")
    first = create(:package, name: "library/node")
    second = create(:package, name: "library/other")
    [first, second].each do |image|
      version = create(:version, package: image)
      create(:dependency, :express, package: image, version: version)
    end
    %w[4.18.2 4.19.0].each do |requirement|
      create(:dependency, :express, package: first, version: create(:version, package: first),
             requirements: requirement)
    end
    path = package_usage_path(usage.ecosystem, usage.name)
    get path
    assert_select ".card", count: 2
    assert_select ".card", text: /library\/node/ do |cards|
      assert_equal 1, cards.first.text.scan("4.18.2").size
      assert_includes cards.first.text, "4.19.0"
    end
    second.destroy!
    assert_no_queries_match(/FROM "dependencies"/) { get path }
    assert_select ".card", count: 1
    assert_select ".card-title a", text: first.name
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
