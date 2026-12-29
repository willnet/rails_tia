RSpec.describe RailsTia::JunitReport do
  def write_junit(dir, name, body)
    path = File.join(dir, name)
    File.write(path, body)
    path
  end

  # rspec_junit_formatter emits the file attribute in the form "./spec/...".
  let(:xml_a) do
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <testsuite>
        <testcase file="./spec/models/user_spec.rb" time="1.5" name="a"/>
        <testcase file="./spec/models/user_spec.rb" time="0.5" name="b"/>
        <testcase file="./spec/jobs/import_job_spec.rb" time="2.0" name="c"/>
      </testsuite>
    XML
  end

  let(:xml_b) do
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <testsuite>
        <testcase file="./spec/requests/users_request_spec.rb" time="3.0" name="d">
          <failure message="boom">detail</failure>
        </testcase>
        <testcase file="./spec/models/user_spec.rb" time="1.0" name="e">
          <error message="kaboom">detail</error>
        </testcase>
      </testsuite>
    XML
  end

  it 'sums durations by spec file across processes' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'a.xml', xml_a)
      write_junit(dir, 'b.xml', xml_b)

      durations = described_class.load_dir(dir).durations

      expect(durations['spec/models/user_spec.rb']).to eq 3.0
      expect(durations['spec/jobs/import_job_spec.rb']).to eq 2.0
      expect(durations['spec/requests/users_request_spec.rb']).to eq 3.0
    end
  end

  it 'counts both failure and error elements as failures' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'a.xml', xml_a)
      write_junit(dir, 'b.xml', xml_b)

      expect(described_class.load_dir(dir).failed_files)
        .to contain_exactly('spec/requests/users_request_spec.rb', 'spec/models/user_spec.rb')
    end
  end

  it 'identifies failing testcases by classname and name within each spec file' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'a.xml', <<~XML)
        <testsuite>
          <testcase classname="spec.models.user_spec" name="User saves" file="./spec/models/user_spec.rb"><failure/></testcase>
          <testcase classname="spec.models.user_spec" name="User loads" file="./spec/models/user_spec.rb"/>
        </testsuite>
      XML
      write_junit(dir, 'b.xml', <<~XML)
        <testsuite>
          <testcase classname="spec.models.user_spec" name="User deletes" file="./spec/models/user_spec.rb"><error/></testcase>
          <testcase name="Import runs" file="./spec/jobs/import_job_spec.rb"><failure/></testcase>
        </testsuite>
      XML

      expect(described_class.load_dir(dir).failed_testcases).to eq(
        'spec/models/user_spec.rb' => Set[%w(spec.models.user_spec User\ saves), %w(spec.models.user_spec User\ deletes)],
        'spec/jobs/import_job_spec.rb' => Set[[nil, 'Import runs']],
      )
    end
  end

  it 'lists the result of every testcase, including those that share a name' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'a.xml', <<~XML)
        <testsuite>
          <testcase classname="spec.a_spec" name="x" file="./spec/a_spec.rb"><failure/></testcase>
          <testcase classname="spec.a_spec" name="y" file="./spec/a_spec.rb"><skipped/></testcase>
        </testsuite>
      XML
      write_junit(dir, 'b.xml', <<~XML)
        <testsuite>
          <testcase classname="spec.a_spec" name="x" file="./spec/a_spec.rb"><system-out>log</system-out></testcase>
          <testcase name="z"/>
        </testsuite>
      XML

      expect(described_class.load_dir(dir).testcases).to eq(
        'spec/a_spec.rb' => { %w(spec.a_spec x) => %i(failed passed), %w(spec.a_spec y) => %i(skipped) },
      )
    end
  end

  outside = '<testcase name="x" file="spec/a_spec.rb"/>'
  inside = '<testcase name="x" file="spec/a_spec.rb"><error/></testcase>'
  {
    'a suite' => [%(<testsuite errors="1">#{outside}</testsuite>), 1],
    'only the root of several suites' => [%(<testsuites errors="1"><testsuite>#{outside}</testsuite></testsuites>), 1],
    'only one of several suites' => [%(<testsuites><testsuite errors="1"/><testsuite>#{outside}</testsuite></testsuites>), 1],
    'a suite, beyond a testcase with two failures' => [
      '<testsuite failures="1" errors="1"><testcase name="x" file="spec/a_spec.rb"><failure/><failure/></testcase></testsuite>', 1
    ],
    'a suite because of its testcase' => [%(<testsuites errors="1"><testsuite errors="1">#{inside}</testsuite></testsuites>), 0],
  }.each do |name, (xml, count)|
    it "lists #{count} errors outside the testcases if the error is counted by #{name}" do
      Dir.mktmpdir do |dir|
        write_junit(dir, 'a.xml', xml)
        report = described_class.load_dir(dir)

        expect(report.errors_outside_testcases.size).to eq(count)
        expect(report.testcases.keys).to eq(%w(spec/a_spec.rb))
      end
    end
  end

  it 'keeps results from other files when a job timeout truncates an XML report' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'a.xml', xml_a)
      write_junit(dir, 'broken.xml', '<testsuite><testcase file="./spec/x_spec.rb"')

      report = described_class.load_dir(dir)

      expect { report.durations }.to output(/Could not read junit.xml/).to_stderr
      expect(report.durations['spec/models/user_spec.rb']).to eq 2.0
    end
  end

  it 'returns an empty report when no JUnit files exist' do
    Dir.mktmpdir { |dir| expect(described_class.load_dir(dir)).to be_empty }
  end

  it 'assesses expected shards separately from unrelated XML validation errors' do
    Dir.mktmpdir do |dir|
      write_junit(dir, 'ok.xml', xml_a)
      write_junit(dir, 'other.xml', '<other/>')
      report = described_class.load_dir(dir, expected_files: ['./ok.xml'])
      expect(report).to be_complete
      expect(report.missing_files).to be_empty
      expect(report.validation_errors.join).to include('other.xml')
    end
  end
end
