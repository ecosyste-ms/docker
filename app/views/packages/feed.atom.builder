xml.instruct!
xml.feed(xmlns: "http://www.w3.org/2005/Atom") do
  feed_url = package_listing_url(format: :atom)
  xml.id feed_url
  xml.title package_feed_title
  xml.updated (@packages.map(&:updated_at).max || Time.at(0)).utc.iso8601
  xml.author { xml.name "ecosyste.ms" }
  xml.link rel: "self", href: feed_url, type: "application/atom+xml"
  xml.link rel: "alternate", href: package_listing_url, type: "text/html"

  @packages.each do |package|
    url = package_url(package.name, format: nil)
    xml.entry do
      xml.id url
      xml.title package.name
      xml.link href: url
      xml.updated package.updated_at.utc.iso8601
      xml.summary package.description if package.description.present?
    end
  end
end
