# frozen_string_literal: true

require 'spec_helper'

describe 'peadm::inventory_name_fix' do
  include BoltSpec::BoltContext
  around(:each) do |example|
    in_bolt_context do
      example.run
    end
  end

  it 'names the spelling the inventory must use' do
    is_expected.to run.with_params('Primary.example.com').and_return(
      'The inventory target must have Primary.example.com as its name, or as its certname var with Primary.example.com also set as its alias, ' \
      'spelled exactly so (Bolt names are case-sensitive), so that Bolt reaches it by that name.',
    )
  end
end
