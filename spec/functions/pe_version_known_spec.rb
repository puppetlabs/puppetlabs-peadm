# frozen_string_literal: true

require 'spec_helper'

# A PE version that cannot be told apart from "no version" makes backup and restore skip the app
# databases without saying so, so the plans warn whenever this is false (PE-47071).
describe 'peadm::pe_version_known' do
  ['2025.11.0', '2026.1.0-rc3-44-g4f2ca9f', '2023.8.11', '2025.11.0.1', '2025.11.0 ', "2025.11.0\nextra"].each do |version|
    it "is true for #{version.inspect}" do
      is_expected.to run.with_params(version).and_return(true)
    end
  end

  [nil, '', '2025.11', 'v2025.11.0', ' 2025.11.0', 'garbage', "banner\n2025.11.0"].each do |version|
    it "is false for #{version.inspect}" do
      is_expected.to run.with_params(version).and_return(false)
    end
  end
end
