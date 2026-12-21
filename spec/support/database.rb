# frozen_string_literal: true

require 'sequel'

DB = Sequel.sqlite unless defined?(DB)
Sequel.extension :migration
Sequel::Migrator.run(DB, File.expand_path('../../lib/legion/extensions/synapse/data/migrations', __dir__))

Sequel::Model.db = DB

Legion::Settings.load
Legion::Settings.loader.settings[:data] = { connected: true }

require 'legion/extensions/synapse/data'
