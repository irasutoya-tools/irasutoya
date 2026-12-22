# Contributing

Bug reports and pull requests are welcome. Please follow the [Code of Conduct](CODE_OF_CONDUCT.md) when participating.

See the [architecture guide](docs/architecture.md) for where to start reading the code and specs.

## Set up your development environment

Fork the repository on GitHub and clone your fork. Use the Ruby version in [`.ruby-version`](.ruby-version), then install the Bundler version listed under `BUNDLED WITH` in [`Gemfile.lock`](Gemfile.lock) if needed. From the repository root, install the development dependencies.

```sh
bundle install --jobs 4
```

## Run the checks

Install the TurboJPEG and libwebp shared libraries for the decoder specs. CI uses
[libjpeg-turbo 3.2.2](https://github.com/libjpeg-turbo/libjpeg-turbo/releases/tag/3.2.2)
from the upstream release. On Ubuntu 24.04 x86-64, use the upstream package and
add its library directory to `LD_LIBRARY_PATH` when running the checks. The
POSIX ACL specs use `setfacl` and `getfacl` from the `acl` package.

```sh
sudo apt-get update
sudo apt-get install -y libwebp7 acl
sudo apt-get install -y ./libjpeg-turbo-official_3.2.2_amd64.deb
export LD_LIBRARY_PATH="/opt/libjpeg-turbo/lib64${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
```

CI builds libwebp 1.6.0 from the upstream source archive. To test against the same
version, extract the [libwebp 1.6.0 source archive](https://storage.googleapis.com/downloads.webmproject.org/releases/webp/libwebp-1.6.0.tar.gz),
then build the shared library with CMake and a C compiler.

```sh
cmake -S libwebp-1.6.0 -B libwebp-build -DBUILD_SHARED_LIBS=ON
cmake --build libwebp-build --target webp --parallel 2
export LD_LIBRARY_PATH="$PWD/libwebp-build${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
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
`check_locked_version.rb` verifies that the locked gem version matches the gemspec.
`release_notes.rb` validates the matching changelog entry and prints the notes that will appear
in the release job summary.

Once the release commit is on `master` and CI has passed, push a matching tag in the form `vMAJOR.MINOR.PATCH` to the upstream repository. The [release workflow](.github/workflows/release.yaml) validates the tag against the gem version, writes the matching dated changelog entry to the job summary, builds the gem, and publishes it to RubyGems.org.
