# frozen_string_literal: true

require 'spec_helper'
require_relative '../../tasks/get_code_manager_config'

# The settings peadm::get_code_manager_config can carry from a catalog are
# exactly those peadm::migrate accepts: pe_conf_data overrides peadm's own
# pe.conf keys.
describe 'Peadm::Code_manager_setting' do
  task = GetCodeManagerConfig
  carried = task::CATALOG_SETTINGS.flat_map do |klass, defaults|
    defaults.keys.map { |name| task::CARRIED_AS_PROFILE.include?(name) ? "#{task::PROFILE}::#{name}" : "#{klass}::#{name}" }
  end

  it "lists exactly the task's carried settings" do
    alias_file = File.read(File.join(__dir__, '../../types/code_manager_setting.pp'))
    expect(alias_file[%r{Enum\[(.*)\]}m, 1].scan(%r{'([^']+)'}).flatten.sort).to eq(carried.sort)
  end

  carried.each do |name|
    it { is_expected.to allow_value(name) }
  end

  # Secrets, the settings it names instead of carrying, and others.
  (task::SECRETS.flat_map { |klass, names| names.map { |name| "#{klass}::#{name}" } } +
   task::NOT_CARRIED.flat_map { |klass, defaults| defaults.keys.map { |name| "#{klass}::#{name}" } } + [
     "#{task::CODE_MANAGEMENT}::r10k_known_hosts",
     'puppet_enterprise::profile::master::code_manager_auto_configure',
     'puppet_enterprise::profile::master::r10k_private_key',
     'puppet_enterprise::puppet_master_host',
     'puppet_enterprise::master::code_manager::certname',
     'puppet_enterprise::master::code_management::file_sync_enabled',
     'puppet_enterprise::master::code_manager::sources::x',
   ]).each do |name|
    it { is_expected.not_to allow_value(name) }
  end
end
