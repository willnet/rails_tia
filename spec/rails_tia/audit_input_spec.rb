require 'rails_tia/cli'

RSpec.describe 'JUnit input validation for audits' do
  cases = {
    'a missing directory' => nil,
    'a directory with no XML files' => {},
    'a mix of valid and malformed XML files' => { 'ok.xml' => '<testsuite/>', 'broken.xml' => '<testsuite>' },
    'a failing test case with no file attribute' => { 'a.xml' => '<testsuite><testcase><failure/></testcase></testsuite>' },
    'a test case with an error and a blank file attribute' => { 'a.xml' => '<testsuite><testcase file=" "><error/></testcase></testsuite>' },
    'an empty file' => { 'a.xml' => '' },
    'a non-JUnit XML file' => { 'a.xml' => '<unrelated/>' },
  }

  cases.each do |name, files|
    it "rejects #{name}" do
      Dir.mktmpdir do |root|
        dir = File.join(root, 'junit')
        FileUtils.mkdir_p(dir) if files
        files&.each { |path, xml| File.write(File.join(dir, path), xml) }
        predicted = File.join(root, 'predicted.txt')
        File.write(predicted, "spec/a_spec.rb\n")
        report = RailsTia::JunitReport.load_dir(dir)
        allow(report).to receive(:warn)
        result = RailsTia::Audit.new(junit_report: report, predicted_specs: ['spec/a_spec.rb']).call
        expect(result).not_to be_ok
        expect(result.validation_errors).not_to be_empty
        expect(result.summary).to include('Cannot validate audit')
        expect(result.summary).not_to include('No missed failures')
        expect { expect(RailsTia::Cli.start(['audit', '--junit', dir, '--predicted', predicted])).to eq(1) }
          .to output(/Cannot validate audit/).to_stderr
      end
    end
  end

  ['<testsuite/>', '<testsuites><testsuite/></testsuites>',
   '<testsuite><testcase file="spec/a_spec.rb"/></testsuite>'].each do |xml|
    it "accepts a valid suite with no failures (#{xml})" do
      Dir.mktmpdir do |root|
        File.write(File.join(root, 'a.xml'), xml)
        report = RailsTia::JunitReport.load_dir(root)
        result = RailsTia::Audit.new(junit_report: report, predicted_specs: []).call
        expect(result).to be_ok
        expect(report.parsed_file_count).to eq(1)
        expect(report.validation_errors).to eq([])
        predicted = File.join(root, 'predicted.txt')
        File.write(predicted, '')
        expect { expect(RailsTia::Cli.start(['audit', '--junit', root, '--predicted', predicted])).to eq(0) }
          .to output(/No missed failures/).to_stderr
      end
    end
  end

  it 'reports missed failures from valid JUnit input through the CLI' do
    Dir.mktmpdir do |root|
      File.write(File.join(root, 'a.xml'), '<testsuite><testcase file="./spec/a_spec.rb"><failure/></testcase></testsuite>')
      predicted = File.join(root, 'predicted.txt')
      File.write(predicted, "spec/b_spec.rb\n")
      expect { expect(RailsTia::Cli.start(['audit', '--junit', root, '--predicted', predicted])).to eq(1) }
        .to output(/Prediction missed 1 failing specs/).to_stderr
    end
  end

  it 'records unreadable files and retains results from valid files' do
    Dir.mktmpdir do |root|
      ok = File.join(root, 'ok.xml')
      File.write(ok, '<testsuite><testcase file="spec/a_spec.rb" time="2"><failure/></testcase></testsuite>')
      report = RailsTia::JunitReport.new([File.join(root, 'missing.xml'), ok])
      expect { report.durations }.to output(/Could not read junit.xml/).to_stderr
      expect(report.durations).to eq('spec/a_spec.rb' => 2.0)
      expect(report.failed_files).to contain_exactly('spec/a_spec.rb')
      expect(report.parsed_file_count).to eq(1)
      expect(report.validation_errors.size).to eq(1)
    end
  end

  def audit_with(root, *options)
    junit = File.join(root, 'junit')
    FileUtils.mkdir_p(junit)
    File.write(File.join(junit, 'shard.xml'), '<testsuite><testcase file="spec/a_spec.rb"><failure/></testcase></testsuite>')
    File.write(File.join(root, 'predicted.txt'), '')
    RailsTia::Cli.start(['audit', '--root', root, '--junit', junit, '--predicted', File.join(root, 'predicted.txt'),
                         *options])
  end

  {
    'a missing directory' => nil,
    'a directory with no XML files' => {},
    'a malformed XML file' => { 'a.xml' => '<testsuite>' },
    'a failing test case with no file attribute' => { 'a.xml' => '<testsuite><testcase><failure/></testcase></testsuite>' },
  }.each do |name, files|
    it "cannot validate the audit with a baseline JUnit of #{name}" do
      Dir.mktmpdir do |root|
        baseline = File.join(root, 'baseline')
        FileUtils.mkdir_p(baseline) if files
        files&.each { |path, xml| File.write(File.join(baseline, path), xml) }

        expect { expect(audit_with(root, '--baseline-junit', baseline)).to eq(1) }
          .to output(/Cannot validate audit:\n  - Baseline JUnit: /).to_stderr
      end
    end
  end

  it 'rejects a baseline linked to a current JUnit file' do
    Dir.mktmpdir do |root|
      baseline = File.join(root, 'baseline')
      FileUtils.mkdir_p(baseline)
      File.symlink('../junit/shard.xml', File.join(baseline, 'previous.xml'))

      expect { expect(audit_with(root, '--baseline-junit', baseline)).to eq(1) }
        .to output(/same JUnit XML file/).to_stderr
    end
  end

  it 'fails when an ignore file cannot be read' do
    Dir.mktmpdir do |root|
      [File.join(root, 'missing.txt'), root].each do |path|
        expect { expect(audit_with(root, '--ignore', path)).to eq(1) }
          .to output(/Cannot read ignore file: .*#{Regexp.escape(File.basename(path))}/).to_stderr
      end
    end
  end
end
