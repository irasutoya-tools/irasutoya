# frozen_string_literal: true

version = Gem::Specification.load('irasutoya.gemspec').version.to_s
heading = /^## \[#{Regexp.escape(version)}\] - \d{4}-\d{2}-\d{2}\s*$/
title, *lines = File.readlines('CHANGELOG.md').drop_while { |line| !heading.match?(line) }
notes = lines.take_while { |line| !line.start_with?('## ') }.join.rstrip
abort "CHANGELOG.md must contain release notes for #{version}." if notes.empty?

summary_path = ARGV.first
File.open(summary_path, 'a') { |summary| summary.puts title, notes } if summary_path
