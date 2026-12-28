require 'rails_tia/cli'

RSpec.describe 'init' do
  it 'creates a usable Rails configuration in the project root' do
    specs = %w[spec/models/admin/user_spec.rb spec/requests/admin/users_spec.rb]
    with_project(specs) do |root|
      Dir.chdir(root) do
        expect { expect(RailsTia::Cli.start(['init'])).to eq(0) }.to output(/Created/).to_stdout
      end

      config = RailsTia::Configuration.load(root: root)
      expect(config.all_specs).to match_array(specs)
      expect(config.full_run_path?('.rails_tia.yml')).to be(true)
      expect(config.full_run_token).to eq('spec')
      expect(config.app_dirs).to eq(%w[app lib])
      %w[Gemfile.lock .env .env.test config/initializers/auth.rb db/schema.rb app/views/shared/_menu.html.erb
         spec/support/login.rb .circleci/config.yml].each do |path|
        expect(config.full_run_path?(path)).to be(true)
      end
      expect(config.full_run_path?('app/models/admin/user.rb')).to be(false)

      mapping = RailsTia::StaticMapping.new(config.static_mapping_rules, root: root)
      expect(mapping.specs_for('app/models/admin/user.rb')).to eq([specs.first])
      expect(mapping.specs_for('app/controllers/admin/users_controller.rb')).to eq([specs.last])
      expect(mapping.specs_for('app/views/admin/users/index.html.erb')).to eq([specs.last])
    end
  end

  it 'generates a Minitest preset from the test directory under --root' do
    model = 'test/models/admin/user_test.rb'
    controller = 'test/controllers/admin/users_controller_test.rb'
    integration = 'test/integration/admin/users_test.rb'
    browser = 'test/system/login_test.rb'
    tests = [model, controller, integration, browser]
    with_project(tests) do |root|
      expect { expect(RailsTia::Cli.start(['init', '--root', root])).to eq(0) }.to output(/Created/).to_stdout
      config = RailsTia::Configuration.load(root: root)
      expect(config.all_specs).to match_array(tests)
      expect(config.full_run_token).to eq('test/')
      %w[.rails_tia.yml .env .env.test test/test_helper.rb test/application_system_test_case.rb test/fixtures/users.yml
         test/support/login.rb test/test_helpers/session_test_helper.rb .circleci/config.yml].each do |path|
        expect(config.full_run_path?(path)).to be(true)
      end
      mapping = RailsTia::StaticMapping.new(config.static_mapping_rules, root: root)
      expect(mapping.specs_for('app/models/admin/user.rb')).to eq([model])
      expect(mapping.specs_for('app/controllers/admin/users_controller.rb')).to contain_exactly(controller, integration)
      expect(mapping.specs_for('app/views/admin/users/index.html.erb')).to contain_exactly(controller, integration)
      expect(mapping.specs_for('app/javascript/application.js')).to eq([browser])
    end
  end

  it 'defaults to RSpec in mixed projects and allows an explicit Minitest configuration alongside it' do
    with_project(%w[spec/models/user_spec.rb test/models/user_test.rb]) do |root|
      expect { RailsTia::Cli.start(['init', '--root', root]) }.to output(/Created/).to_stdout
      expect(RailsTia::Configuration.load(root: root).all_specs).to eq(['spec/models/user_spec.rb'])

      path = File.join(root, 'minitest.yml')
      options = ['init', '--runner', 'minitest', '--root', root, '--config', path]
      expect { expect(RailsTia::Cli.start(options)).to eq(0) }.to output(/Created/).to_stdout
      config = RailsTia::Configuration.load(path, root: root)
      expect(config.all_specs).to eq(['test/models/user_test.rb'])
      expect(config.full_run_path?('minitest.yml')).to be(true)
    end
  end

  it 'rejects an unknown runner before writing a configuration' do
    with_project([]) do |root|
      expect { expect(RailsTia::Cli.start(['init', '--runner', 'unknown', '--root', root])).to eq(1) }
        .to output(/invalid argument/).to_stderr
      expect(File.exist?(File.join(root, '.rails_tia.yml'))).to be(false)
    end
  end

  it 'preserves an existing configuration even when it cannot be parsed' do
    with_project([]) do |root|
      path = File.join(root, '.rails_tia.yml')
      File.write(path, 'unfinished: [')
      expect { expect(RailsTia::Cli.start(['init', '--root', root])).to eq(1) }.to output(/already exists/).to_stderr
      expect(File.read(path)).to eq('unfinished: [')
    end
  end

  it 'selects system and feature specs for frontend changes with the generated preset' do
    browser_specs = %w[spec/system/admin/login_spec.rb spec/features/search_spec.rb]
    model_spec = 'spec/models/user_spec.rb'
    with_project(browser_specs + [model_spec, 'spec/system/support.rb']) do |root|
      expect { RailsTia::Cli.start(['init', '--root', root]) }.to output(/Created/).to_stdout
      config = RailsTia::Configuration.load(root: root)
      map = RailsTia::Map.new(generated_at: Time.now).add(model_spec, ['app/models/user.rb'])
      predictor = RailsTia::Predictor.new(config: config, map: map)
      frontend = %w[app/javascript/controllers/search.js app/assets/stylesheets/search.css vendor/javascript/lib.js
                    package.json package-lock.json yarn.lock pnpm-lock.yaml bun.lock bun.lockb]
      context = RailsTia::Context.new(changed_files: frontend, merge_request: true)
      result = predictor.call(context, trace: true)

      expect(result).not_to be_full_run
      expect(result.specs).to match_array(browser_specs)
      frontend.each { |path| expect(result.matches.fetch(path)[:static_specs]).to eq(2) }

      browser_specs.each { |spec| File.delete(File.join(root, spec)) }
      expect(predictor.call(context).specs).to be_empty
    end
  end

  it 'covers the specs, code, and conventions of packs when packs have spec directories' do
    root_specs = %w[spec/models/user_spec.rb spec/requests/users_spec.rb spec/system/login_spec.rb]
    model = 'packs/billing/spec/models/invoice_spec.rb'
    request = 'packs/billing/spec/requests/admin/invoices_spec.rb'
    lib = 'packs/billing/spec/lib/tax/rate_spec.rb'
    view = 'packs/billing/spec/views/invoices/show.html.erb_spec.rb'
    browser = 'packs/users/spec/features/sign_up_spec.rb'
    pack_specs = [model, request, lib, view, browser]
    with_project(root_specs + pack_specs + %w[packs/billing/app/models/invoice.rb packs/billing/lib/tax/rate.rb]) do |root|
      expect { expect(RailsTia::Cli.start(['init', '--root', root])).to eq(0) }
        .to output(/Created/).to_stdout.and output(/__ALL_SPECS__.* spec packs/).to_stderr

      config = RailsTia::Configuration.load(root: root)
      expect(config.all_specs).to match_array(root_specs + pack_specs)
      expect(config.full_run_token).to eq('__ALL_SPECS__')
      expect(config.app_dirs).to eq(%w[app lib packs/billing/app packs/billing/lib])

      %w[spec/factories/user.rb packs/billing/spec/factories.rb packs/billing/spec/factories/invoice.rb
         packs/billing/spec/support/stripe.rb packs/billing/spec/fixtures/invoice.json packs/billing/spec/rails_helper.rb
         packs/billing/config/routes.rb packs/billing/app/views/shared/_total.html.erb].each do |path|
        expect(config.full_run_path?(path)).to be(true), path
      end
      expect(config.full_run_path?('packs/billing/app/models/invoice.rb')).to be(false)

      mapping = RailsTia::StaticMapping.new(config.static_mapping_rules, root: root)
      {
        'app/models/user.rb' => ['spec/models/user_spec.rb'],
        'packs/billing/app/models/invoice.rb' => [model],
        'packs/billing/lib/tax/rate.rb' => [lib],
        'packs/billing/app/controllers/admin/invoices_controller.rb' => [request],
        'packs/billing/app/views/admin/invoices/index.html.erb' => [request],
        'packs/billing/app/views/invoices/show.html.erb' => [view],
        'packs/users/app/models/invoice.rb' => [],
        'app/javascript/login.js' => ['spec/system/login_spec.rb', browser],
        'packs/users/app/javascript/sign_up.js' => ['spec/system/login_spec.rb', browser],
      }.each { |source, specs| expect(mapping.specs_for(source)).to match_array(specs), source }

      config.all_specs.each { |path| expect(File.fnmatch?(config.spec_glob, path, RailsTia::Configuration::FNMATCH_FLAGS)).to be(true) }
    end
  end

  it 'reports specs under packs that the generated spec_glob does not match' do
    nested = 'packs/shop/cart/spec/models/item_spec.rb'
    with_project(['spec/models/user_spec.rb', nested]) do |root|
      expect { RailsTia::Cli.start(['init', '--root', root]) }
        .to output(/Created/).to_stdout.and output(
          a_string_including('do not match spec_glob spec/**/*_spec.rb', "1. Adjust spec_glob to include #{nested}",
                             'a full run prints spec,', 'Set full_run_token to __ALL_SPECS__', 'collection command'),
        ).to_stderr
      expect(RailsTia::Configuration.load(root: root).full_run_token).to eq('spec')
    end
  end

  it 'asks only for a wider spec_glob when the generated full run already covers the unmatched pack specs' do
    nested = 'packs/shop/cart/spec/models/item_spec.rb'
    with_project(['spec/models/user_spec.rb', 'packs/shop/spec/models/shop_spec.rb', nested]) do |root|
      unmatched_only = a_string_including("1. Adjust spec_glob to include #{nested}")
                       .and(satisfy('not ask for another full_run_token') { |text| !text.include?('Set full_run_token') })
      expect { RailsTia::Cli.start(['init', '--root', root]) }
        .to output(/Created/).to_stdout.and output(unmatched_only).to_stderr
    end
  end

  it 'maps the Shakapacker source directory for tests to the browser suites' do
    browser = 'spec/system/login_spec.rb'
    settings = {
      "default: &default\n  source_path: ./front-end/src/\ntest:\n  <<: *default\n" => 'front-end/src/login.ts',
      "default:\n  source_path: app/javascript\ntest:\n  source_path: app/front (v2)\n" => 'app/front (v2)/login.ts',
      "production:\n  source_path: client\n" => 'client/login.ts',
    }
    settings.each do |yaml, source|
      %w[rspec minitest].each do |runner|
        test = runner == 'rspec' ? browser : 'test/system/login_test.rb'
        with_project([test, 'config/shakapacker.yml']) do |root|
          File.write(File.join(root, 'config/shakapacker.yml'), yaml)
          expect { expect(RailsTia::Cli.start(['init', '--runner', runner, '--root', root])).to eq(0) }
            .to output(/Created/).to_stdout.and output('').to_stderr

          config = RailsTia::Configuration.load(root: root)
          mapping = RailsTia::StaticMapping.new(config.static_mapping_rules, root: root)
          expect(mapping.specs_for(source)).to eq([test])
          expect(mapping.specs_for('app/javascript/login.js')).to eq([test])
          expect(mapping.specs_for('docs/login.ts')).to be_empty
        end
      end
    end
  end

  it 'adds no frontend rule when the preset already covers the Shakapacker source directory' do
    with_project(%w[plain/spec/a_spec.rb shakapacker/spec/a_spec.rb shakapacker/config/shakapacker.yml]) do |workspace|
      File.write(File.join(workspace, 'shakapacker/config/shakapacker.yml'), "test:\n  source_path: app/javascript/src\n")
      plain, shakapacker = %w[plain shakapacker].map do |name|
        root = File.join(workspace, name)
        expect { RailsTia::Cli.start(['init', '--root', root]) }.to output(/Created/).to_stdout.and output('').to_stderr
        File.read(File.join(root, '.rails_tia.yml'))
      end
      expect(shakapacker).to eq(plain)
    end
  end

  it 'still creates the configuration when the Shakapacker source directory needs manual setup' do
    ["test:\n  source_path: <%= ENV['SOURCE'] %>\n", "<% if true %>\ntest:\n  source_path: client\n<% end %>\n",
     "test:\n  source_path: ../client\n", "test:\n  source_path: /srv/client\n", "test:\n  source_path: .\n"].each do |yaml|
      with_project(%w[spec/system/login_spec.rb config/shakapacker.yml]) do |root|
        File.write(File.join(root, 'config/shakapacker.yml'), yaml)
        expect { expect(RailsTia::Cli.start(['init', '--root', root])).to eq(0) }
          .to output(/Created/).to_stdout.and output(%r{Cannot use source_path from config/shakapacker\.yml}).to_stderr
        config = RailsTia::Configuration.load(root: root)
        expect(RailsTia::StaticMapping.new(config.static_mapping_rules, root: root).specs_for('client/login.ts')).to be_empty
      end
    end
  end

  it 'triggers a full run when the generated configuration changes under a custom name' do
    with_project(['app/spec/models/user_spec.rb', 'app/ci/.keep']) do |workspace|
      Dir.chdir(workspace) do
        relative = 'ci/tia [pr] #1.yml'
        path = File.join('app', relative)
        options = ['--root', 'app', '--config', path]
        expect { expect(RailsTia::Cli.start(['init', *options])).to eq(0) }.to output(/Created/).to_stdout
        config = RailsTia::Configuration.load(path, root: 'app')
        expect(config.full_run_path?('ci/tia p #1.yml')).to be(false)
        expect(config.full_run_path?('.rails_tia.yml')).to be(false)

        RailsTia::Map.new(generated_at: Time.now).add('spec/models/user_spec.rb', ['app/models/user.rb']).dump(config.map_path)
        File.write('changes.txt', relative)
        expect { expect(RailsTia::Cli.start(['select', *options, '--changed-files-from', 'changes.txt'])).to eq(0) }
          .to output("spec\n").to_stdout
      end
    end
  end

  it 'omits the configuration path when the file is outside the project' do
    with_project([]) do |root|
      path = File.join(root, 'custom.yml')
      expect { expect(RailsTia::Cli.start(['init', '--config', path])).to eq(0) }.to output(/Created/).to_stdout
      paths = RailsTia::Configuration.load(path).full_run_paths
      expect(paths).to include('Gemfile')
      expect(paths).not_to include('.rails_tia.yml', path)
    end
  end

  it 'registers the configuration at its tracked path when root or config uses a directory symlink' do
    with_project(%w[app/ci/.keep app-extra/.keep]) do |workspace|
      root = File.join(workspace, 'app')
      linked_root = File.join(workspace, 'linked-app')
      File.symlink(root, linked_root)
      [[root, linked_root, 'one.yml'], [linked_root, root, 'two.yml']].each do |project, directory, name|
        path = File.join(directory, 'ci', name)
        expect { expect(RailsTia::Cli.start(['init', '--root', project, '--config', path])).to eq(0) }.to output(/Created/).to_stdout
        expect(RailsTia::Configuration.load(path, root: project).full_run_path?("ci/#{name}")).to be(true)
      end

      File.symlink(File.join(workspace, 'app-extra'), File.join(root, 'external'))
      path = File.join(root, 'external', 'tia.yml')
      expect { expect(RailsTia::Cli.start(['init', '--root', root, '--config', path])).to eq(0) }.to output(/Created/).to_stdout
      expect(RailsTia::Configuration.load(path, root: root).full_run_path?('external/tia.yml')).to be(false)
    end
  end
end
