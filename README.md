# Irasutoya

Irasutoya is a gem for Ruby developers who want to find [いらすとや](https://www.irasutoya.com) illustrations and fetch their details from code.

[![test](https://github.com/irasutoya-tools/irasutoya/actions/workflows/test.yml/badge.svg)](https://github.com/irasutoya-tools/irasutoya/actions/workflows/test.yml)
[![Gem Version](https://badge.fury.io/rb/irasutoya.svg)](https://badge.fury.io/rb/irasutoya)
[![Code Climate](https://codeclimate.com/github/irasutoya-tools/irasutoya/badges/gpa.svg)](https://codeclimate.com/github/irasutoya-tools/irasutoya)
[![Libraries.io dependency status for GitHub repo](https://img.shields.io/librariesio/github/irasutoya-tools/irasutoya.svg)](https://libraries.io/github/irasutoya-tools/irasutoya)
![](http://ruby-gem-downloads-badge.herokuapp.com/irasutoya?type=total)
![GitHub](https://img.shields.io/github/license/irasutoya-tools/irasutoya.svg)

<p align="center">
  <img src="https://1.bp.blogspot.com/-QU1PrEXerMg/XWS5ZxD-tsI/AAAAAAABUR4/1EuTP776BowewKdMAgnAUpUB5m3O7ve-ACLcBGAs/s1600/computer_screen_programming.png" width="400"/>
</p>

## Features

- Search Irasutoya illustrations by keyword.
- Browse illustrations by category or open a random post.
- Read a post's title, description, and image URLs.

## Installation

Irasutoya requires Ruby 3.3 or later.

Add this line to your application's Gemfile:

```ruby
gem 'irasutoya'
```

Run `bundle install` to install the gem from RubyGems. To install it directly without a Gemfile, run:

```sh
gem install irasutoya
```

### Install the development version

Examples marked **Unreleased** require the current development version. To use it, replace the RubyGems entry in your Gemfile with:

```ruby
gem 'irasutoya', github: 'irasutoya-tools/irasutoya', branch: 'master'
```

Run `bundle install`, then use `bundle exec ruby` to run scripts with that version.

### Build and install from source

To install a standalone gem from a Git checkout, run the following commands. The
gemspec uses Git to select the files to package.

```sh
git clone https://github.com/irasutoya-tools/irasutoya.git
cd irasutoya
gem build --strict irasutoya.gemspec --output irasutoya-local.gem
gem install ./irasutoya-local.gem
```

## Quick start

Save this example as `find_illustration.rb`:

```ruby
require 'irasutoya'

link = Irasutoya::Irasuto.search(query: 'おじさん').first
if link
  illustration = link.fetch_irasuto
  puts illustration.title
  puts illustration.image_url
else
  puts 'No illustrations found.'
end
```

From the directory where you saved the script, run `bundle exec ruby find_illustration.rb` if you installed with Bundler, or `ruby find_illustration.rb` if you installed with `gem install`. The script searches Irasutoya and prints the title and image URL of the first match.

![Terminal output from ruby find_illustration.rb showing the first match's Japanese title and image URL](.github/images/quick-start.png)

## Usage

See [Getting started](docs/getting-started.md) for a walkthrough from search results to illustration details.
See the [Ruby API reference](docs/usage.md) for pagination, return values, and fetch behavior.
See [Troubleshooting](docs/troubleshooting.md) for empty results and fetch errors.

**Unreleased.** In the [development version](#install-the-development-version), fetches raise `Timeout::Error` when they exceed a 10-second deadline. Each call to `Irasutoya::Irasuto.search` or `Irasutoya::Irasuto.random` shares one deadline across its requests, including redirects. Lazy browsing gives each listing page its own deadline.
**Unreleased.** In the [development version](#install-the-development-version), fetch operations limit successful HTML responses to 4 MiB, feed responses to 1 MiB, and image downloads to 10 MiB.
They raise `Irasutoya::ResponseTooLargeError` when the decoded response body exceeds its limit.
For gzip and deflate responses, the same limit also applies separately to the compressed body.
HTML fetches that receive an HTTP error response raise `OpenURI::HTTPError`. The diagnostic body may be empty.

```ruby
# Irasuto
irasuto = Irasutoya::Irasuto.random #=> returns Irasuto instance
irasuto.url
irasuto.title
irasuto.description
irasuto.image_url
irasuto.image_urls
irasuto.has_multiple_images
irasuto.postthumb_image_url

irasuto_links = Irasutoya::Irasuto.search(query: 'おじさん', page: 3) #=> returns array of IrasutoLink instance

# Category
categories = Irasutoya::Category.all #=> returns array of Category instance
category = categories.first
category.title
category.list_url

irasuto_links = category.fetch_irasuto_links #=> returns array of IrasutoLink instance

# IrasutoLinks
irasuto_link = irasuto_links.first
irasuto_link.title
irasuto_link.show_url

irasuto = irasuto_link.fetch_irasuto #=> returns Irasuto instance
```

**Unreleased.** The [development version](#install-the-development-version) adds
`link.thumbnail_url`. Search and category results expose the thumbnail URL embedded in each listing
card. The URL keeps the size specified in the source and can be used for a
preview without fetching the detail page. Cards without a usable thumbnail
return `nil` from `thumbnail_url`.

### Browse search and category results

**Unreleased.** Both enumerators require the [development version](#install-the-development-version).

```ruby
shortlist = Irasutoya::Irasuto.each_search_result(query: '猫').take(10)

category = Irasutoya::Category.all.find { |entry| entry.title == '猫' }
match = category&.each_irasuto_link&.find { |link| link.title.include?('黒猫') }
```

Both methods return an Enumerator when called without a block. They fetch listing pages
as needed and yield `IrasutoLink` objects. Use `take` or `find` to stop early, and call
`fetch_irasuto` on a chosen link to load its details.

### Open a saved or shared post URL

**Unreleased.** `from_url` requires the [development version](#install-the-development-version).

Save this example as `open_illustration.rb`. Run `bundle exec ruby open_illustration.rb`
followed by a saved or shared post URL.

```ruby
require 'irasutoya'

reopened = Irasutoya::Irasuto.from_url(ARGV.fetch(0))
puts reopened.title
puts reopened.description
puts reopened.image_url
```

`from_url` accepts absolute HTTP and HTTPS URLs on `www.irasutoya.com` with the default port
and no embedded credentials. It fetches the page over HTTPS. It raises `ArgumentError` for
invalid URLs, URLs outside the trusted origin, and pages that lack a post title or usable image URL.

### Download an illustration

**Unreleased.** `download_image` requires the [development version](#install-the-development-version).

By default, `download_image` selects the first image. A post can list HTTP images,
but downloading one raises `ArgumentError`. This example selects the first HTTPS
image instead. Save it as `download_illustration.rb` and run
`bundle exec ruby download_illustration.rb` followed by a post URL.

```ruby
require 'irasutoya'
require 'uri'

illustration = Irasutoya::Irasuto.from_url(ARGV.fetch(0))
index = illustration.image_urls.index { |url| URI.parse(url).scheme == 'https' }
abort 'This post has no HTTPS images.' unless index

bytes = illustration.download_image('illustration', index: index)
puts "Saved #{bytes} bytes"
```

The method returns the number of bytes written. It preserves the original image
format, so a `.png` filename won't convert a JPEG to PNG.

Indexes start at `0`, and `index: -1` selects the last image.
An out-of-range index raises `ArgumentError`
before the downloader accesses the filesystem or network.

On Windows, install optional native decoders in Ruby's binary directory
(`RbConfig::CONFIG['bindir']`). Supported filenames are `turbojpeg.dll` or
`libturbojpeg.dll` for JPEG and `libwebp-7.dll`, `libwebp.dll`, or `webp.dll` for
WebP. Install their non-system dependencies in the same directory. Downloads
use the built-in image checks when a native decoder is unavailable.

## Configuration

**Unreleased.** For page and feed requests, the
[development version](#install-the-development-version) reads proxy settings from the environment:

- `https_proxy` sets the proxy for HTTPS requests. If it selects no proxy, HTTPS requests also check `http_proxy` using the HTTPS destination port.
- `http_proxy` sets the proxy for HTTP requests. Use an `http://` proxy URL for either variable.
- `no_proxy` lists destinations that should connect directly. A host and port such as
  `www.irasutoya.com:443` bypasses both proxy settings for that endpoint.

For an authenticated proxy, include the username and password in the proxy URL, for example
`http://alice:p%40ss@proxy.example:8080`. The development version percent-decodes the
credentials before connecting, so `p%40ss` is sent as `p@ss`.

Image downloads always connect directly.

## Changelog

See [CHANGELOG.md](CHANGELOG.md) for notable changes in each release.

## Contributing

Bug reports and pull requests are welcome on GitHub at https://github.com/irasutoya-tools/irasutoya. This project is intended to be a safe, welcoming space for collaboration, and contributors are expected to adhere to the [Contributor Covenant](http://contributor-covenant.org) code of conduct.

## License

The gem is available as open source under the terms of the [MIT License](https://opensource.org/licenses/MIT).

## Code of Conduct

Everyone interacting in the Irasutoya project’s codebases, issue trackers, chat rooms and mailing lists is expected to follow the [code of conduct](https://github.com/irasutoya-tools/irasutoya/blob/master/CODE_OF_CONDUCT.md).

## Author

[@unhappychoice](https://unhappychoice.com)
