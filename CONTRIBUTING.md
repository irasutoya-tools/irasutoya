# Contributing

Bug reports and pull requests are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md) when participating.

See the [architecture guide](docs/architecture.md) for where to start reading the code and specs.

## Set up your development environment

Fork the repository on GitHub and clone your fork. Use the Ruby version in [`.ruby-version`](.ruby-version), then install the Bundler version listed under `BUNDLED WITH` in [`Gemfile.lock`](Gemfile.lock) if needed. From the repository root, install the development dependencies.

```sh
bundle install --jobs 4
```

## Run the checks

Install the TurboJPEG and libwebp shared libraries to run the decoder specs
(the `libturbojpeg` and `libwebp7` packages on Ubuntu 24.04).
Run the same tests, lint, formatting, type checks, and gem build used by [CI](.github/workflows/test.yml).

```sh
ruby script/release_notes.rb
bundle exec rspec
bundle exec rubocop lib
bundle exec rubocop --only Layout
bundle exec steep check --jobs=2
gem build irasutoya.gemspec
```

Run `bundle exec rubocop --fix-layout` to apply Ruby formatting corrections.

The scraping specs use saved HTML and feed responses in [`spec/files/`](spec/files/). When changing a parser, update or add a fixture and a spec if needed to cover the behavior.

## Open a pull request

1. Create a branch from the upstream `master` branch.
2. Make a focused change and run the checks above.
3. Commit with a Conventional Commit subject, such as `docs: clarify installation`.
4. Push your branch to your fork and open a pull request against `irasutoya-tools/irasutoya:master`. Describe what changed, why, and which checks you ran. Link a related issue if there is one.

## Release a new version

Update `lib/irasutoya/version.rb` and `CHANGELOG.md`, then run `bundle lock` to update the version in `Gemfile.lock`. Submit those changes in a pull request.

Use the heading `## [MAJOR.MINOR.PATCH] - YYYY-MM-DD` for the new version in `CHANGELOG.md`. Include release notes with at least one non-whitespace character before the next level-two heading or the end of the file. Pull request CI and the tag workflow run the same validation against the gemspec version.

Once the release commit is on `master` and CI has passed, push a matching tag in the form `vMAJOR.MINOR.PATCH` to the upstream repository. The [release workflow](.github/workflows/release.yaml) validates the tag against the gem version, writes the matching dated changelog entry to the job summary, builds the gem, and publishes it to RubyGems.org.
