source ENV['GEM_SOURCE'] || 'https://rubygems.org'

def location_for(place_or_version, fake_version = nil)
  git_url_regex = %r{\A(?<url>(https?|git)[:@][^#]*)(#(?<branch>.*))?}
  file_url_regex = %r{\Afile:\/\/(?<path>.*)}

  if place_or_version && (git_url = place_or_version.match(git_url_regex))
    [fake_version, { git: git_url[:url], branch: git_url[:branch], require: false }].compact
  elsif place_or_version && (file_url = place_or_version.match(file_url_regex))
    ['>= 0', { path: File.expand_path(file_url[:path]), require: false }]
  else
    [place_or_version, { require: false }]
  end
end

group :development do
  gem "json", '= 2.1.0',                         require: false if Gem::Requirement.create(['>= 2.5.0', '< 2.7.0']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "json", '= 2.3.0',                         require: false if Gem::Requirement.create(['>= 2.7.0', '< 3.0.0']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "json", '= 2.5.1',                         require: false if Gem::Requirement.create(['>= 3.0.0', '< 3.0.5']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "json", '= 2.6.1',                         require: false if Gem::Requirement.create(['>= 3.1.0', '< 3.1.3']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "json", '= 2.7.2',                         require: false if Gem::Requirement.create(['>= 3.2.0', '< 4.0.0']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "racc", '~> 1.4.0',                        require: false if Gem::Requirement.create(['>= 2.7.0', '< 3.0.0']).satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  # i18n >= 1.15.0 uses Fiber[] (Fiber storage), which requires Ruby >= 3.2. Pin to the
  # last 3.1-compatible release on older Rubies so rake spec_prep doesn't abort in CI.
  gem "i18n", '< 1.15.0',                        require: false if Gem::Requirement.create('< 3.2.0').satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  # Ruby 4.0 dropped benchmark/ostruct/logger/csv/base64 from the implicit default-gem set.
  # puppet and github_changelog_generator still `require` them without declaring the
  # dependency themselves, so without this rake/bundle exec aborts with a LoadError on 4.0+.
  ruby4_default_gems_removed = Gem::Requirement.create('>= 4.0.0').satisfied_by?(Gem::Version.new(RUBY_VERSION.dup))
  gem "benchmark", require: false if ruby4_default_gems_removed
  gem "ostruct",   require: false if ruby4_default_gems_removed
  gem "logger",    require: false if ruby4_default_gems_removed
  gem "csv",       require: false if ruby4_default_gems_removed
  gem "base64",    require: false if ruby4_default_gems_removed
  gem "voxpupuli-puppet-lint-plugins", '~> 5.0', require: false
  gem "facterdb", '~> 1.18',                     require: false
  gem "metadata-json-lint", '~> 3.0',            require: false
  gem "puppetlabs_spec_helper", '~> 6.0',        require: false
  gem "rspec-puppet-facts", '~> 2.0',            require: false
  gem "codecov", '~> 0.2',                       require: false
  gem "simplecov-cobertura", '~> 3.2',            require: false
  gem "dependency_checker", '~> 1.0.0',          require: false
  gem "parallel_tests", '= 3.12.1',              require: false
  gem "pry", '~> 0.10',                          require: false
  gem "simplecov-console", '~> 0.5',             require: false
  gem "puppet-debugger", '~> 1.0',               require: false
  gem "rubocop", '= 1.79.0',                     require: false
  gem "rubocop-performance", '= 1.25.0',         require: false
  gem "rubocop-rspec", '= 3.6.0',                require: false
  gem "rubocop-rspec_rails", '~> 2.31.0',        require: false
  gem "rubocop-factory_bot", '~> 2.27.1',        require: false
  gem "rubocop-capybara", '~> 2.22.1',           require: false
  gem "rb-readline", '= 0.5.5',                  require: false, platforms: [:mswin, :mingw, :x64_mingw]
  gem "bolt", '>= 4.0.0',                        require: false
  gem "github_changelog_generator", '1.16.4',    require: false
  gem "octokit", '4.21.0',                       require: false if Gem::Version.new(RUBY_VERSION.dup) >= Gem::Version.new('4.0.0')
  gem "orchestrator_client", '< 0.7.1',          require: false if Gem::Version.new(RUBY_VERSION.dup) >= Gem::Version.new('4.0.0')
  gem "yard", '>= 0.9.44',                       require: false
  gem "openssl", '< 4',                          require: false if Gem::Version.new(RUBY_VERSION.dup) < Gem::Version.new('4.0.0')
end
group :system_tests do
  gem "puppet_litmus", '~> 2.0', require: false, platforms: [:ruby, :x64_mingw]
  gem "serverspec", '~> 2.41',   require: false
end
group :release_prep do
  gem "puppet-strings", '~> 4.0', '!= 4.1.3', require: false
  gem "puppetlabs_spec_helper", '~> 6.0', require: false
end

puppet_version = ENV['PUPPET_GEM_VERSION']
facter_version = ENV['FACTER_GEM_VERSION']
hiera_version = ENV['HIERA_GEM_VERSION']

gems = {}

gems['puppet'] = location_for(puppet_version)

# If facter or hiera versions have been specified via the environment
# variables
gems['facter'] = location_for(facter_version) if facter_version
gems['hiera'] = location_for(hiera_version) if hiera_version

# When PUPPET_FORGE_TOKEN is set, resolve puppet/facter/hiera from the private
# puppetcore gem source instead of rubygems.org. This is how pre-release builds
# (e.g. Puppet 9, ahead of its public rubygems release) get consumed -- see
# "How to consume the private puppetcore gems" on Confluence. Declaring them
# together in one `source do...end` block, rather than per-gem `source:`,
# avoids Bundler resolving their dependencies from the wrong (public) source.
if ENV['PUPPET_FORGE_TOKEN']
  source 'https://rubygems-puppetcore.puppet.com' do
    gems.each { |gem_name, gem_params| gem gem_name, *gem_params }
  end
else
  gems.each { |gem_name, gem_params| gem gem_name, *gem_params }
end

# Evaluate Gemfile.local and ~/.gemfile if they exist
extra_gemfiles = [
  "#{__FILE__}.local",
  File.join(Dir.home, '.gemfile'),
]

extra_gemfiles.each do |gemfile|
  if File.file?(gemfile) && File.readable?(gemfile)
    eval(File.read(gemfile), binding)
  end
end
# vim: syntax=ruby
