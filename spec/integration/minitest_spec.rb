require_relative '../support/rails_app_runner'

RSpec.describe 'Minitest map collection' do
  def with_app
    RailsAppRunner.with_app(mode: :eager) do |app|
      File.write(File.join(app.root, '.rails_tia.yml'), "spec_glob: 'test/**/*_test.rb'\nfull_run_token: 'test/'\n")
      yield app
    end
  end

  def run_tests(app, parallel: nil, paths: ['test/'], collect: true, requires: [])
    env = {
      'BUNDLE_GEMFILE' => Bundler.default_gemfile.to_s,
      'RAILS_ENV' => 'test', 'FIXTURE_EAGER_LOAD' => 'true', 'FIXTURE_PARALLEL_WITH' => parallel,
      'RAILS_TIA_REPORT_DIR' => File.join(app.root, 'tmp', 'reports'),
      'PARALLEL_WORKERS' => nil, 'DATABASE_URL' => nil, 'RAILS_TIA_CONFIG' => nil,
      'RAILS_TIA_FRAGMENT_PATH' => File.join(app.root, 'tmp', 'fragment.json.gz'),
      'GITHUB_RUN_ID' => '1201', 'CI_PIPELINE_ID' => nil,
    }
    command = [RbConfig.ruby, *requires.map { |path| "-r#{path}" }]
    command.push('-rbundler/setup', '-rrails_tia/minitest') if collect
    command += ['bin/rails', 'test', *paths, '--seed', '19']
    app.capture(env, command)
  end

  def fragment(app)
    RailsTia::Map.load(File.join(app.root, 'tmp', 'fragment.json.gz'))
  end

  [nil, 'processes'].each do |parallel|
    it "selects runnable consumers and reproduces the full suite failures using #{parallel || 'serial execution'}" do
      with_app do |app|
        output, status = run_tests(app, parallel: parallel)
        expect(status).to be_success, output
        expect(output).to include('2 processes') if parallel
        report_path = Dir[File.join(app.root, 'tmp/reports/map_worker-*.json')].fetch(0)
        report = JSON.parse(File.read(report_path))
        expect(report).to include('spec_count' => 3, 'example_count' => 4, 'failed' => false)
        expect(report['timings_seconds']['coverage']).to be_positive
        map = fragment(app)
        expect(map.stale?(max_age_days: 1)).to be(false)
        expect(map.run_id).to eq('1201')
        consumers = %w[test/account_test.rb test/shared_test.rb]
        expect(map.specs.to_a.sort).to eq(consumers + ['test/unrelated_test.rb'])
        expect(map.specs_for('app/services/suite_after.rb')).to eq(map.specs)
        expect(map.specs_for('app/views/tracking/_boot.html.erb')).to be_empty
        %w[app/models/account.rb app/views/tracking/_shared.html.erb app/services/nested_before.rb
           app/services/nested_after.rb].each do |path|
          expect(map.specs_for(path)).to contain_exactly('test/account_test.rb')
        end
        expect(map.specs_for('test/support/shared_checks.rb').to_a.sort).to eq(consumers)

        source = 'app/services/shared_value.rb'
        selected = app.predict(map, [source]).specs
        expect(selected).to eq(consumers)
        app.mutate!('source' => source, 'before' => "'shared value'", 'after' => "'broken'")
        [selected, ['test/']].each do |paths|
          log, exit_status = run_tests(app, paths: paths, parallel: parallel, collect: paths == ['test/'])
          expect(exit_status.exitstatus).to eq(1), log
          expect(log.scan(/^(\w+Test)#test_shared /).flatten.sort).to eq(%w[AccountTest SharedTest]), log
        end
        expect(app.predict(fragment(app), [source])).to be_full_run
      end
    end
  end

  it 'attributes a preloaded constant to its reader in a Rails worker' do
    with_app do |app|
      File.write(File.join(app.root, 'app/services/config.rb'), "module Config; LIMIT = 10; end\n")
      File.write(File.join(app.root, 'app/services/policy.rb'), <<~SOURCE)
        class Policy
          def self.limit
            Config::LIMIT
          end
        end
      SOURCE
      File.write(File.join(app.root, 'test/policy_test.rb'), <<~SOURCE)
        require_relative 'test_helper'
        class PolicyTest < ActiveSupport::TestCase
          def test_limit
            assert_equal 10, Policy.limit
          end
        end
      SOURCE
      output, status = run_tests(app, parallel: 'processes')
      expect(status).to be_success, output
      expect(fragment(app).specs_for('app/services/config.rb')).to contain_exactly('test/policy_test.rb')
    end
  end

  it 'maps a preloaded form to the test that allocates it in a Rails worker', if: RUBY_ENGINE == 'ruby' do
    with_app do |app|
      FileUtils.mkdir_p(File.join(app.root, 'app/forms'))
      File.write(File.join(app.root, 'app/forms/contact_form.rb'), "class ContactForm; end\n")
      File.write(File.join(app.root, 'app/forms/summary_form.rb'), "class SummaryForm; end\n")
      File.open(File.join(app.root, 'test/test_helper.rb'), 'a') { |f| f.puts "Minitest.after_run { SummaryForm.new }" }
      File.write(File.join(app.root, 'app/forms/boot_form.rb'), "class BootForm; end\n")
      File.write(File.join(app.root, 'test/contact_test.rb'), <<~RUBY)
        require_relative 'test_helper'
        BootForm.new
        class ContactTest < ActiveSupport::TestCase
          def test_contact
            assert_instance_of ContactForm, ContactForm.new
          end
        end
      RUBY
      output, status = run_tests(app, parallel: 'processes')
      expect(status).to be_success, output
      map = fragment(app)
      expect(map.specs_for('app/forms/contact_form.rb')).to contain_exactly('test/contact_test.rb')
      expect(map.specs_for('app/forms/summary_form.rb')).to eq(map.specs)
      expect(map.specs_for('app/forms/boot_form.rb')).to be_empty

      File.open(File.join(app.root, '.rails_tia.yml'), 'a') { |f| f.puts "rails:\n  object_allocations: false" }
      output, status = run_tests(app, parallel: 'processes')
      expect(status).to be_success, output
      disabled = fragment(app)
      expect(disabled.specs_for('app/forms/contact_form.rb')).to be_empty
      expect(disabled.specs_for('app/forms/summary_form.rb')).to be_empty
    end
  end

  it 'invalidates the previous fragment before loading a suite that fails to boot' do
    with_app do |app|
      output, status = run_tests(app)
      expect(status).to be_success, output
      File.open(File.join(app.root, 'test/test_helper.rb'), 'a') { |f| f.puts "raise 'boot error'" }
      output, status = run_tests(app)
      expect(status).not_to be_success
      expect(output).to include('boot error')
      expect(fragment(app).stale?(max_age_days: 1)).to be(true)
    end
  end

  {
    'oneshot_lines' => 'Minitest mapping requires line coverage, but coverage was started with oneshot_lines',
    'branches' => 'Minitest mapping requires line coverage (lines: true)',
  }.each do |mode, message|
    it "rejects #{mode} coverage before running tests instead of saving a map without dependencies" do
      with_app do |app|
        setup = File.join(app.root, 'coverage_setup.rb')
        File.write(setup, "require 'coverage'\nCoverage.start(#{mode}: true)\n")
        output, status = run_tests(app, parallel: 'processes', requires: [setup])
        expect(status).not_to be_success
        expect(output.scan(message).size).to eq(1), output
        expect(output).not_to include('Running 4 tests')
        expect(fragment(app).stale?(max_age_days: 1)).to be(true)
      end
    end
  end

  [nil, 'processes'].each do |parallel|
    it "accepts coverage started without explicit modes using #{parallel || 'serial execution'}" do
      with_app do |app|
        setup = File.join(app.root, 'coverage_setup.rb')
        File.write(setup, "require 'coverage'\nCoverage.start\n")
        output, status = run_tests(app, parallel: parallel, requires: [setup])
        expect(status).to be_success, output
        map = fragment(app)
        expect(map.stale?(max_age_days: 1)).to be(false)
        expect(map.specs_for('app/models/account.rb')).to contain_exactly('test/account_test.rb')
      end
    end
  end

  it 'rejects thread-parallel collection and leaves a stale fragment' do
    with_app do |app|
      output, status = run_tests(app, parallel: 'threads')
      expect(status).not_to be_success
      expect(output).to include('does not support thread-parallel tests')
      expect(fragment(app).stale?(max_age_days: 1)).to be(true)
    end
  end

  it 'selects both files when a reopened class includes a shared test' do
    with_app do |app|
      File.write(File.join(app.root, 'test/a_test.rb'), <<~RUBY)
        require_relative 'test_helper'
        class ReopenedTest < ActiveSupport::TestCase
        end
      RUBY
      File.write(File.join(app.root, 'test/b_test.rb'), <<~RUBY)
        require_relative 'test_helper'
        require_relative 'support/shared_checks'
        class ReopenedTest < ActiveSupport::TestCase
          include SharedChecks
        end
      RUBY
      File.write(File.join(app.root, 'test/child_test.rb'), <<~RUBY)
        require_relative 'a_test'
        class ChildTest < ReopenedTest
        end
      RUBY
      output, status = run_tests(app)
      expect(status).to be_success, output
      source = 'app/services/shared_value.rb'
      selected = app.predict(fragment(app), [source]).specs
      expect(selected).to include('test/a_test.rb', 'test/b_test.rb')
      expect(app.predict(fragment(app), ['test/b_test.rb']).specs).to include('test/a_test.rb', 'test/child_test.rb')
      app.mutate!('source' => source, 'before' => "'shared value'", 'after' => "'broken'")
      output, status = run_tests(app, paths: selected, collect: false)
      expect(status.exitstatus).to eq(1), output
      expect(output).to include('ReopenedTest#test_shared', 'ChildTest#test_shared')
    end
  end

  it 'rejects branch-only coverage restarted during a test without loading more project files' do
    with_app do |app|
      File.write(File.join(app.root, 'test/restart_test.rb'), <<~RUBY)
        require_relative 'test_helper'
        class RestartTest < ActiveSupport::TestCase
          def test_restart
            Coverage.result
            Coverage.start(branches: true)
            assert_equal 'shared value', SharedValue.call
          end
        end
      RUBY
      output, status = run_tests(app, paths: ['test/restart_test.rb'])
      expect(status).not_to be_success
      expect(output).to include('Coverage restarted'), output
      expect(app.predict(fragment(app), ['app/services/shared_value.rb'])).to be_full_run
    end
  end

  it 'rejects an empty snapshot after coverage restarts in after_run' do
    with_app do |app|
      File.open(File.join(app.root, 'test/test_helper.rb'), 'a') do |file|
        file.puts 'Minitest.after_run { Coverage.result; Coverage.start(lines: true) }'
      end
      output, status = run_tests(app)
      expect(status).not_to be_success
      expect(output).to include('Coverage restarted'), output
      expect(fragment(app).stale?(max_age_days: 1)).to be(true)
    end
  end

  { 'after_run' => nil, 'parallelize_teardown' => 'processes' }.each do |hook, parallel|
    it "finishes with a diagnostic and falls back when #{hook} stops coverage" do
      with_app do |app|
        receiver = parallel ? 'ActiveSupport::TestCase' : 'Minitest'
        File.open(File.join(app.root, 'test/test_helper.rb'), 'a') do |file|
          file.puts "#{receiver}.#{hook} { Coverage.result }"
        end
        output, status = run_tests(app, parallel: parallel)
        expect(status).not_to be_success
        expect(output).to include('Coverage stopped before Minitest map collection finished'), output
        expect(output).to include('expected 2 worker maps, received 0') if parallel
        expect(app.predict(fragment(app), ['app/models/account.rb'])).to be_full_run
      end
    end
  end

  it 'rejects test bodies that Rails runs in an isolated child process' do
    with_app do |app|
      File.write(File.join(app.root, 'test/isolated_test.rb'), <<~RUBY)
        require_relative 'test_helper'
        require 'active_support/testing/isolation'
        class IsolatedTest < ActiveSupport::TestCase
          include ActiveSupport::Testing::Isolation
          def test_value
            assert_equal 'shared value', SharedValue.call
          end
        end
      RUBY
      output, status = run_tests(app, parallel: 'processes')
      expect(status).not_to be_success
      expect(output).to include('ActiveSupport::Testing::Isolation'), output
      expect(app.predict(fragment(app), ['app/services/shared_value.rb'])).to be_full_run
    end
  end

  it 'fails collection when a Rails worker completes without delivering its map' do
    with_app do |app|
      File.open(File.join(app.root, 'test/test_helper.rb'), 'a') do |file|
        file.puts <<~'HOOK'
          ActiveSupport::TestCase.parallelize_setup do |worker|
            if worker.zero?
              RailsTia::MinitestCollector.current.define_singleton_method(:write_worker) { }
            end
          end
        HOOK
      end
      output, status = run_tests(app, parallel: 'processes')
      expect(status).not_to be_success
      expect(output).to include('expected 2 worker maps, received 1'), output
      expect(fragment(app).stale?(max_age_days: 1)).to be(true)
    end
  end
end
