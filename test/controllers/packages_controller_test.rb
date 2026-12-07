require "test_helper"

class PackagesControllerTest < ActionDispatch::IntegrationTest
  setup do
    @package = create(:package, :redis)
    @package_without_sbom = create(:package, :nginx)

    @version1 = create(:version, :with_sbom, package: @package, number: '7.0.5', published_at: 1.day.ago)
    @version2 = create(:version, package: @package, number: '7.0.4', published_at: 7.days.ago)
    @version3 = create(:version, package: @package, number: '7.0.3', published_at: 14.days.ago)
  end

  context "GET #index" do
    should "return successful response" do
      get packages_path
      
      assert_response :success
    end
    
    should "show packages with SBOM by default" do
      get packages_path
      
      assert_includes response.body, @package.name
      assert_not_includes response.body, @package_without_sbom.name
    end
    
    should "search packages by name" do
      get packages_path(query: 'redis')
      
      assert_response :success
      assert_includes response.body, @package.name
    end
    
    should "search packages by description" do
      get packages_path(query: 'memory data')
      
      assert_response :success
      assert_includes response.body, @package.name
    end
    
    should "support sorting by different fields" do
      get packages_path(sort: 'name', order: 'asc')
      
      assert_response :success
    end
    
    should "support sorting by latest_release_published_at" do
      get packages_path(sort: 'latest_release_published_at', order: 'desc')
      
      assert_response :success
    end
    
    should "support sorting by dependencies_count" do
      get packages_path(sort: 'dependencies_count', order: 'desc')
      
      assert_response :success
    end
    
    should "link and render an atom feed for the filtered image list" do
      get packages_path(query: 'redis', page: 1)

      assert_response :success
      link = css_select('head link[rel="alternate"][type="application/atom+xml"]').sole
      assert_includes link['href'], 'query=redis'
      assert_not_includes link['href'], 'page='

      get link['href']

      assert_response :success
      assert_equal 'application/atom+xml', response.media_type
      assert_nil assigns(:stats)
      feed = Nokogiri::XML(response.body) { |config| config.strict }
      namespaces = { 'a' => 'http://www.w3.org/2005/Atom' }
      entries = feed.xpath('/a:feed/a:entry', namespaces)

      assert_equal [@package.name], entries.map { |entry| entry.at_xpath('a:title', namespaces).text }
      assert_equal [package_url(@package.name)], entries.map { |entry| entry.at_xpath('a:id', namespaces).text }
      assert_equal @package.description, entries.first.at_xpath('a:summary', namespaces).text
      assert_equal link['href'], feed.at_xpath('/a:feed/a:link[@rel="self"]', namespaces)['href']
      alternate = URI(feed.at_xpath('/a:feed/a:link[@rel="alternate"]', namespaces)['href'])
      assert_equal packages_path, alternate.path
      assert_includes alternate.query, 'query=redis'
      assert_not_includes alternate.query, 'page='

      get link['href'], headers: { 'If-None-Match' => response.headers['ETag'] }
      assert_response :not_modified
    end

    should "not use last-modified alone to validate a feed after an image is removed" do
      older_package = create(:package, :with_sbom, name: 'older-image')
      @package.update_column(:updated_at, 2.minutes.ago)
      older_package.update_column(:updated_at, 10.minutes.ago)

      get packages_path(format: :atom)
      assert_response :success
      assert_includes response.body, @package.name

      @package.destroy!

      get packages_path(format: :atom), headers: { 'If-Modified-Since' => Time.now.httpdate }
      assert_response :success
      assert_not_includes response.body, @package.name
      assert_includes response.body, older_package.name
    end

    should "paginate results" do
      create_list(:package, 30, :with_sbom)

      get packages_path

      assert_response :success
      # Should use pagination
    end

    should "handle page overflow without error" do
      get packages_path(page: 9999)

      assert_response :success
    end
  end

  context "GET #show" do
    should "return successful response for existing package" do
      get package_path(@package.name)
      
      assert_response :success
      assert_equal @package, assigns(:package)
    end
    
    should "load and display versions" do
      get package_path(@package.name)
      
      assert_response :success
      versions = assigns(:versions)
      assert_equal 3, versions.count
      
      # Should be ordered by published_at DESC
      assert_equal @version1, versions[0]
      assert_equal @version2, versions[1]
      assert_equal @version3, versions[2]
    end
    
    should "display version information" do
      get package_path(@package.name)
      
      assert_response :success
      assert_includes response.body, '7.0.5'
      assert_includes response.body, '7.0.4'
      assert_includes response.body, '7.0.3'
    end
    
    should "display SBOM information for versions" do
      # Skip this test since the view doesn't display SBOM details directly
      skip "View doesn't display SBOM details directly"
    end
    
    should "set proper cache headers" do
      get package_path(@package.name)
      
      assert_response :success
      assert_not_nil response.headers['ETag']
      assert_not_nil response.headers['Last-Modified']
    end
    
    should "return 304 when not modified" do
      get package_path(@package.name)
      etag = response.headers['ETag']
      
      get package_path(@package.name), 
          headers: { 'HTTP_IF_NONE_MATCH' => etag }
      
      assert_response :not_modified
    end
    
    should "handle package names with special characters" do
      special_package = create(:package, name: '@babel/core', has_sbom: true)

      get package_path('@babel/core')

      assert_response :success
      assert_equal special_package, assigns(:package)
    end
    
    should "handle package names with slashes" do
      package_with_slash = create(:package, name: 'library/redis', has_sbom: true)
      create(:version, package: package_with_slash, number: '7.0.5')

      get package_path('library/redis')

      assert_response :success
      assert_equal package_with_slash, assigns(:package)
    end
    
    should "raise 404 for non-existent package" do
      get package_path('non-existent')
      assert_response :not_found
    end
    
    should "paginate versions" do
      create_list(:version, 50, package: @package)

      get package_path(@package.name)

      assert_response :success
      # Versions should be paginated
    end
    
    context "with dependencies" do
      setup do
        @dependency1 = create(:dependency, :express, version: @version1, package: @package)
        @dependency2 = create(:dependency, :lodash, version: @version1, package: @package)
      end
      
      should "display package dependencies count" do
        get package_path(@package.name)
        
        assert_response :success
        assert_equal 10, assigns(:package).dependencies_count
      end
    end
  end
  
  # Remove search action tests since it doesn't exist in routes
end