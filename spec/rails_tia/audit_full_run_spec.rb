require 'rails_tia/cli'

RSpec.describe 'Auditing full-run predictions' do
  def audit(root, predicted, *options)
    path = File.join(root, 'predicted.txt')
    File.write(path, predicted)
    RailsTia::Cli.start(['audit', '--root', root, '--junit', File.join(root, 'junit'),
                         '--predicted', path, *options])
  end

  around do |example|
    Dir.mktmpdir do |root|
      @root = root
      FileUtils.mkdir_p(File.join(root, 'junit'))
      File.write(File.join(root, 'junit/result.xml'),
                 '<testsuite><testcase file="./spec/a_spec.rb"><failure/></testcase></testsuite>')
      example.run
    end
  end

  it 'recognizes the default full-run token' do
    expect { expect(audit(@root, "spec\n")).to eq(0) }.to output(/No missed failures/).to_stderr
  end

  it 'reads the custom full-run token from the configuration under --root' do
    File.write(File.join(@root, '.rails_tia.yml'), 'full_run_token: all-tests')
    expect { expect(audit(@root, "all-tests\n")).to eq(0) }.to output(/No missed failures/).to_stderr
  end

  it 'gives the configuration specified by --config precedence for the full-run token' do
    File.write(File.join(@root, '.rails_tia.yml'), 'full_run_token: other')
    config = File.join(@root, 'custom.yml')
    File.write(config, 'full_run_token: all-tests')
    expect { expect(audit(@root, "all-tests\n", '--config', config)).to eq(0) }
      .to output(/No missed failures/).to_stderr
  end

  it 'requires the full-run token to match the entire prediction' do
    ["spec/b_spec.rb\n", "spec\nspec/b_spec.rb\n", "spec-extra\n"].each do |prediction|
      expect { expect(audit(@root, prediction)).to eq(1) }.to output(/Prediction missed/).to_stderr
    end
  end

  it 'rejects full-run predictions when JUnit reports are missing, malformed, or omit the failing spec path' do
    [nil, '<testsuite>', '<testsuite><testcase><failure/></testcase></testsuite>'].each do |xml|
      path = File.join(@root, 'junit/result.xml')
      xml ? File.write(path, xml) : File.delete(path)
      expect { expect(audit(@root, "spec\n")).to eq(1) }.to output(/Cannot validate audit/).to_stderr
    end
  end
end
