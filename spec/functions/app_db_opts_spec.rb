# frozen_string_literal: true

require 'spec_helper'

# peadm::app_db_opts derives the recovery option names of the app databases that
# backup and restore handle generically from peadm::pe_db_names, so a database
# added there cannot silently fall out of backup again (PE-47071).
describe 'peadm::app_db_opts' do
  it 'returns no options when the PE version is unknown' do
    is_expected.to run.with_params(nil).and_return([])
  end

  it 'returns only inventory for PE versions older than 2023.8' do
    is_expected.to run.with_params('2021.7.9').and_return(['inventory'])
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

  it 'adds code-manager on PE 2026.0' do
    is_expected.to run.with_params('2026.0.0').and_return(['inventory', 'hac', 'patching', 'infra-assistant', 'workflow', 'code-manager'])
  end
end
