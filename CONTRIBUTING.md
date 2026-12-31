# Contributing

Bug reports and pull requests are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md) when participating.

See the [architecture guide](docs/architecture.md) for where to start reading the code and specs.

## Set up your development environment

Fork the repository on GitHub and clone your fork. Use the Ruby version in [`.ruby-version`](.ruby-version), then install the Bundler version listed under `BUNDLED WITH` in [`Gemfile.lock`](Gemfile.lock) if needed. From the repository root, install the development dependencies.

```sh
bundle install --jobs 4
```

## Run the checks

On Ubuntu 24.04 x86-64, install libwebp for the decoder specs and the ACL tools
for the POSIX ACL specs.

```sh
sudo apt-get update
sudo apt-get install -y libwebp7 acl
```

Download and verify TurboJPEG 3.2.2 using the SHA-256 checksum from
[CI](.github/workflows/test.yml). Extract the package into a private temporary
directory without root privileges. Run each block as a unit and keep the same
shell open for the checks so that `LD_LIBRARY_PATH` stays set.

```sh
jpeg_dir=$(mktemp -d) &&
package="$jpeg_dir/libjpeg-turbo.deb" &&
curl -fsSL "https://github.com/libjpeg-turbo/libjpeg-turbo/releases/download/3.2.2/libjpeg-turbo-official_3.2.2_amd64.deb" -o "$package" &&
echo "40922c3c597c204626dda0dc853c30950e8df28611389a5211e475482d82ff5b  $package" | sha256sum --check &&
dpkg-deb --extract "$package" "$jpeg_dir" &&
export LD_LIBRARY_PATH="$jpeg_dir/opt/libjpeg-turbo/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

To use the same libwebp version as CI, verify the 1.6.0 source archive and build
the shared library with CMake and a C compiler.

```sh
webp_dir=$(mktemp -d) &&
archive="$webp_dir/libwebp.tar.gz" &&
curl -fsSL "https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz" -o "$archive" &&
echo "e4ab7009bf0629fd11982d4c2aa83964cf244cffba7347ecd39019a9e38c4564  $archive" | sha256sum --check &&
tar -xzf "$archive" -C "$webp_dir" &&
cmake -S "$webp_dir/libwebp-1.6.0" -B "$webp_dir/libwebp-build" -DBUILD_SHARED_LIBS=ON &&
cmake --build "$webp_dir/libwebp-build" --target webp --parallel 2 &&
export LD_LIBRARY_PATH="$webp_dir/libwebp-build${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

Run the release checks, tests, lint, formatting, type checks, and gem build used by [CI](.github/workflows/test.yml).

```sh
ruby .github/scripts/check_locked_version.rb
ruby .github/scripts/release_notes.rb
bundle exec rspec
bundle exec rake lint
bundle exec rubocop --only Layout . .github/scripts
bundle exec steep check --jobs=2
gem build --strict irasutoya.gemspec
```

`bundle exec rake lint` runs all configured RuboCop checks on `lib` and the Lint and Security cops across the repository, including `.github/scripts`.
It rejects duplicate gem and group declarations in the Gemfile, deprecated source shortcuts such as
`source :rubygems`, and `source 'http://rubygems.org'`.
It also rejects duplicate or deprecated gemspec attribute assignments and checks that the minimum
Ruby version in `irasutoya.gemspec` matches `TargetRubyVersion` in `.rubocop.yml`.
It rejects `RUBY_VERSION` and `Ruby::VERSION` in the gemspec because they reflect the Ruby version
used to build the gem and can change which dependencies are published.
Run `bundle exec rubocop --fix-layout . .github/scripts` to apply Ruby formatting corrections.

`bundle exec steep check --jobs=2` also fails on Ruby syntax errors and unexpected errors during type checking.

Run `actionlint` from the repository root to check GitHub Actions workflows.
CI uses [actionlint 1.7.12](https://github.com/rhysd/actionlint/releases/tag/v1.7.12).

The scraping specs use saved HTML and feed responses in [`spec/files/`](spec/files/). When changing a parser, update or add a fixture and a spec if needed to cover the behavior.

## Open a pull request

1. Create a branch from the upstream `master` branch.
2. Make a focused change and run the checks above.
3. Commit with a Conventional Commit subject, such as `docs: clarify installation`.
4. Push your branch to your fork and open a pull request against `irasutoya-tools/irasutoya:master`. Describe what changed, why, and which checks you ran. Link a related issue if there is one.

## Release a new version

Update `lib/irasutoya/version.rb`, then run `bundle lock` to update the version in `Gemfile.lock`.
In `CHANGELOG.md`, add exactly one heading for the new version in the form
`## [MAJOR.MINOR.PATCH] - YYYY-MM-DD`. Use a valid calendar date and include release notes
before the next level-two heading or the end of the file. HTML comments alone do not count as notes.

Before opening a pull request, run both [release checks](#run-the-checks).
`check_locked_version.rb` verifies that the locked gem comes from the repository root and its version matches the gemspec.
`release_notes.rb` validates the matching changelog entry and prints the notes that will appear
in the release job summary.

Once the release commit is on `master` and CI has passed, push a matching tag in the form `vMAJOR.MINOR.PATCH` to the upstream repository. The [release workflow](.github/workflows/release.yaml) validates the tag against the gem version, writes the matching dated changelog entry to the job summary, builds the gem, and publishes it to RubyGems.org.
