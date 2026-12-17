# Architecture

## Follow a search from results to details

1. [`Irasuto.search`][irasuto] builds the search URL and passes it to
   [`PageLoader`][loader]. The loader follows older-results links to reach the
   requested page. Lazy search and [category browsing][category] use the same
   loader to fetch pages as the caller consumes results.
2. [`HasDocumentFetcher`][fetcher] fetches HTML and parses it with Nokogiri.
   [`HasListPageParser`][list-parser] extracts each listing card's title,
   detail link, and optional thumbnail. The loader resolves relative detail
   links against the listing URL and builds `IrasutoLink` objects.
3. [`IrasutoLink#fetch_irasuto`][link] hands the selected URL back to the loader.
   [`HasShowPageParser`][detail-parser] extracts the title, description, and
   image URLs. The loader requires a title and at least one image URL before
   building an `Irasuto`. Direct URL lookups use the same detail loader.

## Follow a Blogger feed request

[`Irasuto`][irasuto] uses [`BloggerFeedClient`][feed-client] for three lookups.
The client encodes the query, calls [`ResponseFetcher`][response] with a 1 MiB
limit, and extracts the `feed` object from JSON or JSONP. It disables redirects,
so an HTTP 302 raises `Net::HTTPRetriableError` without contacting the redirect
target.

- `Irasuto.recent` requests one JSON page. Its `feed_link` helper turns entries
  with a usable title and trusted post URL into `IrasutoLink` objects.
- `Irasuto.each_published_between` requests JSON pages on demand. It checks
  each publication timestamp against the Japan-local date range before
  passing the entry to the same `feed_link` helper.
- `Irasuto.random` requests JSONP and loads the selected post's detail page
  immediately. The other two methods leave that request to `IrasutoLink#fetch_irasuto`.

`Irasuto.random` picks an entry's index from the feed's post count. [`FeedCountCache`][feed-count-cache]
coalesces concurrent count refreshes behind a short-lived cache, so simultaneous
`Irasuto.random` calls share one refresh instead of issuing concurrent feed requests.
The cache instance itself is deliberately process-wide: `Irasuto` and every subclass
inherit the same `FEED_COUNT_CACHE` constant, so the cached count, its TTL, and the
in-flight refresh are shared across the whole class hierarchy. A subclass's own
`fetch_feed_count` override still runs the refresh, because `random_entry` builds the
fetch callable from the actual receiver at call time instead of relying on the cache's
own fallback block.

## Follow an HTTP request

Unlike feed requests, HTML requests can follow redirects within the trusted
origin. The HTML fetcher uses the [shared redirect follower][redirects] to cap
the number of hops. Both the HTML fetcher and `ResponseFetcher` use the
[shared HTTP transport][transport], which pools Net::HTTP connections and
enforces the caller's response size limit while reading the body.

## Follow an image download

1. [`Irasuto#download_image`][irasuto] selects the image URL and resolves the
   destination path. [`ImageStaging`][posix-staging] on POSIX or
   [`WindowsImageStaging`][windows-staging] on native Windows creates a
   temporary file inside a private staging directory beside the destination.
2. [`ResponseFetcher`][response] streams the response into the staged file
   under the download size and time limits.
3. [`ImageValidator`][image-validator] identifies PNG, JPEG, GIF, or WebP by
   its byte signature and dispatches to the corresponding format validator.
   After successful validation, the platform's staging module moves the file
   into place. On POSIX, [`DownloadDestination`][download-destination] applies
   the destination permissions before the move. A failed download or validation
   leaves an existing file intact.

## Find the relevant specs

- For listing cards or thumbnails, start with the [incomplete listing card
  specs][listing-spec]. For page navigation, see the [search pagination
  specs][pagination-spec].
- For detail fields and image extraction, start with the [illustration
  specs][detail-spec].
- For request deadlines and connection reuse, see the [fetch timeout
  specs][timeout-spec] and [HTTP connection specs][connection-spec].
- For shared feed validation, see the [feed envelope specs][envelope-spec].
  For entry filtering and pagination, see the [recent posts specs][recent-spec]
  and [publication range specs][range-spec].
- For feed-count caching and coalescing, see the [feed count cache
  specs][feed-count-cache-spec] and [random feed count specs][random-feed-count-spec].
- For image format checks, start with the [image validator specs][image-validator-spec].
  For streaming and destination file behavior, see the [download specs][download-spec].

The parser specs use saved pages under [`spec/files/`][fixtures]. See
[Contributing][contributing] for setup and check commands.

[irasuto]: ../lib/irasutoya/irasuto.rb
[loader]: ../lib/irasutoya/page_loader.rb
[category]: ../lib/irasutoya/category.rb
[fetcher]: ../lib/irasutoya/modules/has_document_fetcher.rb
[list-parser]: ../lib/irasutoya/modules/has_list_page_parser.rb
[link]: ../lib/irasutoya/irasuto_link.rb
[detail-parser]: ../lib/irasutoya/modules/has_show_page_parser.rb
[feed-client]: ../lib/irasutoya/blogger_feed_client.rb
[response]: ../lib/irasutoya/response_fetcher.rb
[transport]: ../lib/irasutoya/http_transport.rb
[redirects]: ../lib/irasutoya/redirect_follower.rb
[feed-count-cache]: ../lib/irasutoya/feed_count_cache.rb
[image-validator]: ../lib/irasutoya/image_validator.rb
[posix-staging]: ../lib/irasutoya/image_staging.rb
[windows-staging]: ../lib/irasutoya/windows_image_staging.rb
[download-destination]: ../lib/irasutoya/download_destination.rb
[listing-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/incomplete_list_cards_spec.rb
[pagination-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/search_pagination_spec.rb
[detail-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/irasuto_spec.rb
[timeout-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/fetch_timeout_spec.rb
[connection-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/http_connection_spec.rb
[envelope-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/feed_envelope_spec.rb
[recent-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/recent_spec.rb
[range-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/publication_range_spec.rb
[feed-count-cache-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/feed_count_cache_spec.rb
[random-feed-count-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/random_feed_count_spec.rb
[image-validator-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/image_validator_spec.rb
[download-spec]: https://github.com/irasutoya-tools/irasutoya/blob/master/spec/irasutoya/download_image_spec.rb
[fixtures]: https://github.com/irasutoya-tools/irasutoya/tree/master/spec/files
[contributing]: ../CONTRIBUTING.md
