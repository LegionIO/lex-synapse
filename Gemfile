# frozen_string_literal: true

source 'https://rubygems.org'

gemspec

group :test do
  gem 'pg', require: false
  gem 'rake'
  gem 'rspec', '~> 3.13'
  gem 'rspec_junit_formatter'
  gem 'rubocop', '~> 1.75'
  gem 'rubocop-legion', '~> 0.1'
  gem 'rubocop-rspec'
  gem 'sequel'
  gem 'simplecov'
  # Preview Ruby needs an extension compiled against its current ABI.
  gem 'sqlite3', force_ruby_platform: RUBY_VERSION.start_with?('4.1.') && RUBY_PATCHLEVEL.negative?
end
