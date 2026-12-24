require "test_helper"

class PackageUsageTest < ActiveSupport::TestCase
  test "update_counts counts each dependent image once" do
    image_a = create(:package, downloads: 100)
    image_b = create(:package, downloads: 100)

    2.times do
      create(:dependency, package: image_a, version: create(:version, package: image_a), ecosystem: "npm", package_name: "lodash")
    end
    create(:dependency, package: image_b, version: create(:version, package: image_b), ecosystem: "npm", package_name: "lodash")

    usage = PackageUsage.create!(ecosystem: "npm", name: "lodash")
    usage.update_counts

    assert_equal 2, usage.dependents_count
    assert_equal 200, usage.downloads_count
  end
end
