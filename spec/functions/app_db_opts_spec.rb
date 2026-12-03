# frozen_string_literal: true

require 'spec_helper'

# peadm::app_db_opts derives the recovery option names of the app databases that
# backup and restore handle generically from peadm::pe_db_names, so a database
# added there cannot silently fall out of backup again (PE-47071).
describe 'peadm::app_db_opts' do
  # CI and release candidate builds carry a suffix in /opt/puppetlabs/server/pe_build. A semantic
  # version range never matches a pre-release, so without normalising it such a build would get
  # only the unconditional databases and the others would be dropped from the backup silently.
  it 'treats a pre-release build as the release it leads up to' do
    is_expected.to run.with_params('2026.1.0-rc3-44-g4f2ca9f').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow', 'code-manager'])
  end

  it 'treats a release candidate of 2025.11 as 2025.11' do
    is_expected.to run.with_params('2025.11.0-rc1').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow'])
  end

  it 'keeps a pre-release of a version before a gate below that gate' do
    is_expected.to run.with_params('2025.5.0-rc2').and_return(['inventory', 'hac', 'patching', 'infra-assistant'])
  end

  it 'returns no options when the PE version is unknown' do
    is_expected.to run.with_params(nil).and_return([])
  end

  ['2025.11.0.1', '2025.11.0 '].each do |version|
    it "treats #{version.inspect} as 2025.11.0" do
      is_expected.to run.with_params(version).and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow'])
    end
  end

  it 'ignores trailing lines after the version' do
    is_expected.to run.with_params("2025.11.0\nextra").and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow'])
  end

  # A version that is not X.Y.Z would fall into pe_db_names' default branch and silently get only inventory
  ['2025.11', 'v2025.11.0', ' 2025.11.0', 'garbage', "banner\n2025.11.0"].each do |version|
    it "returns no options for the unparseable version #{version.inspect}" do
      is_expected.to run.with_params(version).and_return([])
    end
  end

  # An empty pe_build file makes peadm::get_peadm_config report '' as the version.
  it 'returns no options when the PE version is an empty string' do
    is_expected.to run.with_params('').and_return([])
  end

  it 'returns only inventory for PE versions older than 2023.8' do
    is_expected.to run.with_params('2021.7.9').and_return(['inventory'])
  end

  it 'returns only inventory just before hac was added' do
    is_expected.to run.with_params('2023.7.9').and_return(['inventory'])
  end

  it 'adds hac on PE 2023.8' do
    is_expected.to run.with_params('2023.8.0').and_return(['inventory', 'hac'])
  end

  it 'adds patching on PE 2025.0' do
    is_expected.to run.with_params('2025.0.0').and_return(['inventory', 'hac', 'patching'])
  end

  it 'adds infra-assistant on PE 2025.3' do
    is_expected.to run.with_params('2025.3.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant'])
  end

  it 'adds workflow on PE 2025.6' do
    is_expected.to run.with_params('2025.6.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow'])
  end

  it 'does not add ca, which has its own handling, on PE 2025.11' do
    is_expected.to run.with_params('2025.11.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow'])
  end

  # the plans use a far-future version to mean "every app database option"
  it 'returns every app database for a far-future version' do
    is_expected.to run.with_params('9999.0.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow', 'code-manager'])
  end

  it 'adds code-manager on PE 2026.0' do
    is_expected.to run.with_params('2026.0.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow', 'code-manager'])
  end

  # A database added to peadm::pe_db_names needs an option of the same name, or
  # backup and restore skip it silently. This fails until the option exists in
  # the type and in the three default option functions.
  context 'every option it can return' do
    it 'is not empty' do
      expect(newest_options).not_to be_empty
    end

    let(:newest_options) { subject.execute('9999.0.0') }

    ['functions/recovery_opts_all.pp', 'functions/recovery_opts_default.pp', 'functions/migration_opts_default.pp'].each do |file|
      it "is a key in #{file}" do
        source = File.read(File.expand_path("../../#{file}", __dir__))
        newest_options.each { |option| expect(source).to include("'#{option}'") }
      end
    end

    it 'is a key of the Peadm::Recovery_opts type' do
      type_source = File.read(File.expand_path('../../types/recovery_opts.pp', __dir__))
      newest_options.each { |option| expect(type_source).to include("'#{option}'") }
    end
  end

  # The option sets must stay identical, or an option is undef in one of the recovery types
  context 'option keys across the type and the opts functions' do
    let(:type_keys) do
      File.read(File.expand_path('../../types/recovery_opts.pp', __dir__)).scan(%r{^\s*'([a-z-]+)'\s*=>}).flatten.sort
    end

    ['recovery_opts_all', 'recovery_opts_default', 'migration_opts_default'].each do |name|
      it "peadm::#{name} has exactly the keys of Peadm::Recovery_opts" do
        expect(call_function("peadm::#{name}").keys.sort).to eq(type_keys)
      end
    end
  end
end
