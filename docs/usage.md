# Ruby API reference

Load the gem with `require 'irasutoya'`. The classes below are in the `Irasutoya` namespace.

Entries marked **Unreleased** require the [development version](../README.md#install-the-development-version).

## Find illustrations

| Method | Returns | Behavior |
| --- | --- | --- |
| `Irasuto.search(query:, page: 0)` | Array of `IrasutoLink` | Searches for a string query. `page: 0` is the first page. **Unreleased pagination behavior.** Each additional page follows one older-results link. If the requested page is beyond the last page or an older-results link points to a page already fetched in this search, the result is an empty array. |
| `Irasuto.each_search_result(query:, max_pages: 100)` | Enumerator without a block | **Unreleased.** Yields search results across successive listing pages. |
| `Irasuto.random` | `Irasuto` | Chooses an entry from the posts feed and loads its detail page. |
| `Irasuto.recent(limit: 10)` | Array of `IrasutoLink` | **Unreleased.** Lists recently published illustrations in newest-first order. |
| `Irasuto.each_published_between(from:, until:, max_pages: 100)` | Enumerator without a block | **Unreleased.** Yields illustrations published within a date range in newest-first order. |
| `Irasuto.from_url(url)` | `Irasuto` | **Unreleased.** Loads an illustration directly from a post URL. |
| `Category.all` | Array of `Category` | Reads the site's category list. |
| `Category.from_href(page_url, href, title: nil)` | `Category` or `nil` | **Unreleased.** Resolves a category link without fetching the page. |
| `category.fetch_irasuto_links` | Array of `IrasutoLink` | Loads the first listing page for a category. Each category exposes `title` and `list_url`. |
| `category.each_irasuto_link(max_pages: 100)` | Enumerator without a block | **Unreleased.** Yields category results across successive listing pages. |

An `IrasutoLink` exposes `title` and `show_url`. Call `link.fetch_irasuto` to load its detail page and get an `Irasuto`.

**Unreleased.** `link.thumbnail_url` preserves the size specified in the listing and is `nil` when the card has no usable thumbnail.

### Choose a category from the homepage

**Unreleased.** `Category.all` reads the homepage's `詳細カテゴリー` sidebar
widget and returns an empty array if the widget is missing. It resolves links
against the final homepage URL after redirects and skips links that
[`Category.from_href`](#browse-a-category-from-a-link) rejects. Titles come
from the decoded URL label, without the query string.

For links that make the same request, the first `list_url` in sidebar order
wins. HTTP and HTTPS links that differ only by scheme or fragment count as
one request. Different query strings produce separate entries, so two
categories can share a title. To see all listing URLs for a title, use
`select` instead of `find`.

```ruby
matches = Irasutoya::Category.all.select { |category| category.title == '猫' }
puts matches.map(&:list_url)
```

### Browse a category from a link

**Unreleased.** If you already have a category link, pass the URL of the page
where you found it and the link's `href` to `Category.from_href`. Only
`fetch_irasuto_links` makes a request in this example.

```ruby
category = Irasutoya::Category.from_href(
  'https://www.irasutoya.com/',
  '/search/label/%E7%8C%AB?max-results=20'
)
if category
  puts category.title #=> 猫
  category.fetch_irasuto_links.each { |link| puts link.title }
end
```

The method resolves relative links against `page_url` and keeps the query
string in `category.list_url`. It decodes the label as UTF-8, preserving
literal `+` characters. Pass `title:` to use the link text instead.

An empty or malformed link returns `nil`. The resolved URL must use HTTP or
HTTPS on `www.irasutoya.com` with the default port, no embedded credentials,
and a path of the form `/search/label/<label>`. Other URLs return `nil`, as
does a label that decodes to invalid UTF-8 when no title is supplied.

### Discover recently published illustrations

**Unreleased.** Pass an integer from 1 to 100 to `Irasuto.recent`. Other values raise `ArgumentError`.
The method makes one summary feed request under the 10-second deadline and 1 MiB feed cap.
It returns fewer links when the feed has fewer entries or entries lack a usable title or trusted post URL.
Recent links have a `nil` thumbnail URL.

```ruby
recent = Irasutoya::Irasuto.recent(limit: 5)
recent.each { |link| puts link.title }

illustration = recent.first&.fetch_irasuto
puts illustration.published_on if illustration
```

### Browse by publication date

**Unreleased.** Pass Ruby `Date` objects for `from:` and `until:` to browse
Japan-local (UTC+09:00) calendar dates. The range includes `from:` and excludes
`until:`. Although `DateTime` inherits from `Date`, a `DateTime` at either bound
raises `ArgumentError` when traversal begins. An end date at or before the
start date also raises `ArgumentError` when traversal begins.

```ruby
links = Irasutoya::Irasuto.each_published_between(
  from: Date.new(2020, 1, 1),
  until: Date.new(2020, 2, 1)
).take(5)
```

If a timestamp already represents the intended Japan-local calendar date,
use `to_date` to extract that date for a bound.

```ruby
japan_local_timestamp = DateTime.new(2020, 1, 1, 0, 30, 0, '+09:00')
start_date = japan_local_timestamp.to_date #=> Date.new(2020, 1, 1)
```

The method accepts a block or returns an Enumerator. It fetches summary pages
only as needed, with a separate 10-second deadline and 1 MiB cap on each page.
It yields `IrasutoLink` objects without fetching their details. A window with
no matching entries yields nothing.

Each request asks for up to 100 entries. The next page starts after all entries
received, including those skipped because of invalid timestamps or unusable links.
Even a page that yields no matches can lead to another request. Traversal stops
when a page has no entries or the feed has no `rel="next"` link.

Supply a positive integer for `max_pages:` to limit feed requests.
If traversal needs another page after that limit, it raises
`Irasutoya::PageLimitExceededError`.

## Read illustration details

**Unreleased.** `link.fetch_irasuto` and `Irasuto.from_url` raise `ArgumentError` if
the fetched page lacks a nonblank post title or a usable image URL. A successful
call always returns an illustration with at least one image URL.

| Attribute | Value |
| --- | --- |
| `url` | The post URL supplied to the detail loader. **Unreleased.** The development version preserves this URL even when the request follows a redirect or upgrades it to HTTPS. |
| `title`, `description` | The title and description from the fetched post. |
| `image_urls` | An array of image URLs in the order extracted from the page. |
| `image_url` | The first image URL. In v2.0.4, `link.fetch_irasuto` can return an illustration with a `nil` image URL when the post has no images. |
| `has_multiple_images` | `true` when the post has more than one image. |
| `postthumb_image_url` | The first image URL for a post with multiple images, or `nil` otherwise. |
| `categories` | **Unreleased.** An array of `Category` objects in post order, or an empty array when the post has no category links. |
| `published_on` | **Unreleased.** The post's publish date as a `Date`, or `nil` when the detail page has no parsable publish date. |

**Unreleased.** Categories are read from the detail page with no additional request. Use
`illustration.categories.first&.each_irasuto_link&.take(5)` to browse up to five illustrations in the first category.

**Unreleased.** Call `illustration.download_image(path, index: 0)` to fetch the image at `image_urls[index]` and write it to
`path` in binary mode. The destination can be a `String` or a path-like object such as a `Pathname`.
The method returns the number of bytes written. It uses a 10-second deadline and the
[response limits below](#fetch-behavior-in-the-development-version), including a 10 MiB image body limit.
It raises `ArgumentError` when `index` is outside the range of `image_urls`, the initial URL uses a scheme
other than HTTPS, an image destination resolves to a blocked address, or the destination path points to
an existing non-regular file after resolving symbolic links. Redirects to non-HTTPS URLs raise `IOError`.
Every hop must resolve to public IP addresses. Image downloads connect directly to a validated
IP, bypassing environment proxies. An HTTP 206 Partial Content response raises `Net::HTTPError` before
the response body is read and leaves any existing destination file unchanged.
The downloader supports PNG (static only), JPEG, GIF (still or animated), and WebP (still or animated), subject to the limits below.
It checks the byte signature, file boundaries, and image data structure before atomically replacing the destination file.
If `path` is a symbolic link, the downloader preserves the link and writes to its target.
It can also create a missing target when the target's parent directory exists.
On POSIX systems, replacements preserve the existing file's read, write, and execute permissions
and group. On Linux they also preserve the owner and any extended POSIX access ACL.
The downloader opens an existing destination file for writing before replacing it.
If the process lacks write access to that file, the download raises `Errno::EACCES`
even if the parent directory is writable, and the existing file stays intact. New files use
the permissions a regular file created with mode `0666` would receive in the destination directory,
taking the process umask and, on Linux, any default POSIX ACL into account.
On native Windows, the destination volume must support access control lists, as NTFS does.
Published images on Windows retain the private access permissions of the staging file.
Static PNG downloads allow up to 41,943,040 pixels (width × height) and, independently,
up to 80 MiB of decompressed scanline data, including filter bytes.
Each image has a separate 80 MiB limit shared by the decompressed payloads of all `zTXt`, compressed
`iTXt`, and `iCCP` chunks, including chunks before and after `IDAT`. This limit is independent of
the scanline limit.
Exceeding any of these limits raises `IOError` and preserves any existing destination file.
Animated PNGs raise `IOError` and leave the destination unchanged even when they fit all size limits.
GIF downloads allow up to 1,024 frames and 41,943,040 pixels in total, summed across all frame rectangles.
The GIF logical screen may also contain up to 41,943,040 pixels, independently of the frame areas.
Exceeding any GIF limit raises `IOError` and preserves any existing destination file.
JPEG downloads check frame dimensions, scan structure, and the end marker.
When available, the TurboJPEG shared library also checks the scan data of 8-bit sequential and progressive
DCT JPEGs and rejects decode warnings. Use a supported libjpeg-turbo release such as 3.2.2.
Lossless JPEGs and other JPEG encoding modes use the structural checks.
For WebP, the downloader checks RIFF chunk boundaries and image headers, and verifies that animation frames
fit within the canvas. When available, the libwebp shared library
(`libwebp7` on Ubuntu 24.04) also decodes each still image or frame to check the compressed data.
The animated WebP canvas may contain up to 41,943,040 pixels, independently of the frame areas.
Exceeding the canvas limit raises `IOError` and preserves any existing destination file.
JPEG images, WebP still images, and individual WebP animation frames are limited to 41,943,040 pixels
before decoding. The limit also applies when the shared libraries are unavailable.
The sum of all WebP animation frame areas may not exceed 41,943,040 pixels, even when every frame
meets the individual limit. This cumulative limit applies even without libwebp. Exceeding it raises
`IOError` and preserves any existing destination file.
Animated WebP downloads allow up to 1,024 frames, independently of the pixel limits.
The frame-count limit applies with or without libwebp. Exceeding it raises `IOError` and preserves
any existing destination file.
If a decoder cannot be loaded, the downloader uses the structural checks for that format.
Those checks may accept corrupt compressed data inside an otherwise valid image structure.
PNG scanline data is validated incrementally and must match the dimensions and encoding in the image header.
An empty body or a body that fails image validation raises `IOError` and preserves the existing file.

## Proxy configuration

**Unreleased.** The [development version](../README.md#install-the-development-version)
reads proxy settings from the environment for HTML pages and feeds.
`download_image` always connects directly, even when the page that listed the
image was fetched through a proxy.

| Variable | Behavior |
| --- | --- |
| `https_proxy` | First choice for HTTPS requests. Use an HTTP proxy URL such as `http://proxy.example:8080`. |
| `http_proxy` | Used for HTTP requests and as a fallback when `https_proxy` selects no proxy for HTTPS. |
| `no_proxy` | Lists destinations to reach directly. Both proxy lookups use the destination port, so `www.irasutoya.com:443` bypasses both settings for HTTPS. |

To run the [getting started example](getting-started.md#search-and-open-a-match)
through an HTTP proxy, replace the example host and port with your proxy's address.

```sh
https_proxy=http://proxy.example:8080 bundle exec ruby browse_illustrations.rb
```

If you see `Unsupported proxy scheme`, check that the proxy URL starts with
`http://` even for HTTPS destinations. For an authenticated proxy, percent-encode
reserved characters in the username and password. For example, the password in
`http://alice:p%40ss@proxy.example:8080` decodes to `p@ss`. A literal `+` stays `+`.

## Fetch behavior in the development version

- `Irasuto.recent`, `Irasuto.each_published_between`, and `Irasuto.random` raise
  `TypeError` if the parsed Blogger response lacks a top-level `feed` object.
  For example, `{}` and `{"feed":null}` both raise this error. With a valid
  `feed` object but a missing, empty, or non-array `entry` field, `recent`
  returns an empty array and `each_published_between` stops at that page.
- `from_url` accepts absolute HTTP and HTTPS URLs on `www.irasutoya.com` with the default port and no embedded credentials. The request uses HTTPS. A relative URL, an untrusted origin, or a successfully loaded page without a title or image URL raises `ArgumentError`.
- Fetches raise `Timeout::Error` when they exceed the 10-second limit. A call to `Irasuto.search` shares one deadline across its page requests. Lazy enumeration gives each listing page its own deadline. A random lookup shares one deadline across its feed and detail requests.
- `Irasuto.random` caches the feed's positive post count for five minutes. If the first selection
  has no usable post URL, or if its detail request returns HTTP 404 or 410 or loads a page without
  a post title or usable image URL, it makes one more selection within the original deadline.
  This includes a redirect to an HTTP 200 listing that fails detail-page validation. The retry
  refreshes the count or uses a different count already cached by another call. If the second
  selection has no usable post URL, the call raises `RuntimeError`. If its detail page fails
  validation, the call raises `ArgumentError`.
  Other HTTP errors from the first detail request and any HTTP error from the second detail request
  propagate to the caller.
- Each lazy traversal fetches up to `max_pages` listing or feed pages, including pages with no usable results. Pass a positive
  integer to override the default of 100. An invalid value raises `ArgumentError` when traversal starts.
- `each_search_result` and `each_irasuto_link` stop when there is no usable older-results link or when
  pagination revisits a listing page. For feed pagination, see [Browse by publication date](#browse-by-publication-date).
- Requesting another page after reaching the limit raises `Irasutoya::PageLimitExceededError`.
  Results on the last allowed page are yielded in order, and `take` or `find` can stop before the next fetch is needed.
- Successful HTML responses are capped at 4 MiB, feed responses at 1 MiB, and image downloads at 10 MiB. The limits apply to decoded bodies and separately to compressed gzip and deflate bodies. Exceeding either raises `Irasutoya::ResponseTooLargeError`.
- Chunked responses have a separate 10 MiB budget for HTTP chunk framing. Chunk size lines
  (including extensions), chunk terminators, and trailers all count toward this budget.
  Exceeding it also raises `Irasutoya::ResponseTooLargeError`.
- HTML fetches that receive an HTTP error response raise `OpenURI::HTTPError`. Its `io` exposes the response status and headers. The diagnostic body is omitted for HTTP 404 and 410, or if it exceeds 8 KiB, takes too long to read, or cannot be read completely.
- An HTTP 206 Partial Content response raises `OpenURI::HTTPError` with an empty diagnostic body for HTML fetches and `Net::HTTPError` for feed fetches. Both raise before reading the response body.
