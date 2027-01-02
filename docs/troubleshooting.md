# Troubleshooting

## Why did search return an empty array?

`Irasutoya::Irasuto.search` uses zero-based page numbers. Try `page: 0` to check
the first page, or try a broader query.

**Unreleased.** With the [development version](../README.md#install-the-development-version),
a page beyond the last result returns an empty array. To browse results without tracking page numbers, use
`Irasutoya::Irasuto.each_search_result(query: ...)`.

## Why did `Irasuto.random` raise `RuntimeError`?

**Unreleased.** In the [development version](../README.md#install-the-development-version),
the message tells you where the lookup failed.

- `Illustration feed has no entries` means the feed reported a post count of
  zero. The gem does not cache zero, so you can try again later without
  waiting for the five-minute cache to expire.
- `Illustration feed has no usable post URL` means the gem already tried a
  second selection and found no usable post link in that entry. This can
  happen even when the feed reports a positive count.

To find an illustration without relying on the posts feed, use
`Irasutoya::Irasuto.search(query: '猫').first&.fetch_irasuto`. This returns
`nil` if the search finds no links on the first page.

## Why is the thumbnail URL missing?

**Unreleased.** `thumbnail_url` requires the [development version](../README.md#install-the-development-version).
Whether a link has a thumbnail depends on where it came from.

- Search and category results include a thumbnail URL only when the listing
  card contains a usable one.
- `Irasuto.recent` and `Irasuto.each_published_between` build links from the
  posts feed and always leave `thumbnail_url` set to `nil`.

To fall back to the first image, use
`link.thumbnail_url || link.fetch_irasuto.image_url`. This fetches the detail
page only when the thumbnail is missing.

## Why did a search raise `Timeout::Error`?

**Unreleased.** In the [development version](../README.md#install-the-development-version),
a search has a 10-second deadline for the entire call, including any earlier
pages it must fetch to reach the requested page. When browsing results, use
`each_search_result` with `take` or `find` to stop as soon as you have what you
need. Each listing page fetched by the enumerator gets its own deadline.

## Why did `take(1)` raise `Irasutoya::PageLimitExceededError`?

**Unreleased.** In the [development version](../README.md#install-the-development-version),
`take(1)` stops at the first usable result. It can still fetch several pages
if earlier pages have no usable links. `each_search_result`, `each_irasuto_link`,
and `each_published_between` count every page toward `max_pages` (100 by default).
They raise this error if they need another page after reaching the limit.

If you only want results from the first search page, use
`Irasutoya::Irasuto.search(query: '猫').first`. It returns `nil` if that page
has no usable links. To keep looking across more pages, increase the limit,
for example `Irasutoya::Irasuto.each_search_result(query: '猫', max_pages: 150).take(1)`.

## Why did `from_url` raise `ArgumentError`?

**Unreleased.** `from_url` requires the [development version](../README.md#install-the-development-version).
Use an absolute post URL on `www.irasutoya.com` with the default port and no
embedded credentials. If you already have a search result, pass its `show_url`
or call `fetch_irasuto` on it directly. A page that loads without a post title
or an image URL also raises `ArgumentError`.

## Why did `from_url` fail after a redirect?

**Unreleased.** In the [development version](../README.md#install-the-development-version),
even a valid post URL can lead to a redirect error. Check the exception message
to see why the gem stopped.

- `Invalid Location URI` (`OpenURI::HTTPError`) means the redirect had a missing,
  blank, or malformed `Location` header. If you rescue the exception as `error`,
  inspect `error.io.status` for the redirect status and `error.io.meta['location']`
  for the header value, if present.
- `Untrusted Irasutoya page URL` (`ArgumentError`) can refer to a redirect target.
  Each target must resolve to an HTTP or HTTPS URL on `www.irasutoya.com` with
  the default port and no embedded credentials.
- `Irasutoya page redirect cycle detected` (`IOError`) means a redirect points
  back to a page already requested. Changing only the URL fragment (such as
  `#top`) still counts as a repeat.
- `Too many Irasutoya page redirects` (`IOError`) means the server sent another
  redirect after the gem had already followed 10.

Try searching for the illustration again and calling `fetch_irasuto` on the
matching result to use the site's current post URL.

## Why did `download_image` raise `ArgumentError`?

**Unreleased.** `download_image` requires the [development version](../README.md#install-the-development-version).
- **Image selection.** Check `illustration.image_urls` before choosing an index.
  The default `index: 0` selects the first image, and `index: -1` selects the last.
  An index outside the array raises `ArgumentError`.
- **Image URL.** The initial URL must use HTTPS. Every destination, including a
  redirect target, must resolve only to public IP addresses. A blocked address,
  such as a loopback, link-local, or private-network address, raises `ArgumentError`.
  A redirect to a non-HTTPS URL raises `IOError`.
- **Output path.** Choose a new file path or an existing regular file. If the path
  is a symbolic link, the same rule applies to its target.

## Why did `download_image` raise `Errno::EACCES` for an existing output path?

**Unreleased.** On POSIX systems, the downloader opens the existing destination
file for writing before replacing it. If the file is read-only for your process,
a download can raise `Errno::EACCES` even when the parent directory is writable.
Check write access to the file itself or choose a new output path.

## Why did `download_image` raise `Irasutoya::ResponseTooLargeError`?

**Unreleased.** `download_image` requires the [development version](../README.md#install-the-development-version).
The decoded image body or its compressed gzip or deflate body may have exceeded
its 10 MiB limit. Chunked responses also have a separate 10 MiB framing budget.
Large or repeated chunk extensions or trailers can exhaust that budget even when
the image fits within the body limits.
See [Fetch behavior in the development version](usage.md#fetch-behavior-in-the-development-version).

## Why did `download_image` report that the response was empty or unsupported?

**Unreleased.** `download_image` requires the [development version](../README.md#install-the-development-version).
These `IOError` messages mean the server sent an empty body or the downloaded
bytes failed image validation. Check the selected URL in `illustration.image_urls`
for an empty response, an HTML page, or a damaged image. The downloader checks
the image bytes, so changing the destination filename extension has no effect.
See [Read illustration details](usage.md#read-illustration-details) for the
supported formats and image limits. If the post has another image, try its
index, or choose another illustration. A failed validation leaves any existing
destination file untouched.
