require 'json'
require 'rails_tia/cli'

RSpec.describe 'Summarizing run reports' do
  around do |example|
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  end

  def write_selection(recorded_at, name)
    data = {
      'schema_version' => 1, 'type' => 'select', 'report_id' => name, 'recorded_at' => recorded_at,
      'run_id' => name, 'full_run' => false, 'spec_ratio' => 0.25, 'changed_files_source' => 'ci',
    }
    File.write(File.join(@dir, "select-#{name}.json"), JSON.generate(data))
  end

  # Returns the exit status, standard output, and standard error.
  def run_stats(*arguments)
    out = StringIO.new
    err = StringIO.new
    original = [$stdout, $stderr]
    $stdout = out
    $stderr = err
    status = RailsTia::Cli.start(['stats', *arguments])
    [status, out.string, err.string]
  ensure
    $stdout, $stderr = original
  end

  it 'prints a text summary by default and JSON on request' do
    write_selection('2026-12-04T12:00:00Z', 'early')
    write_selection('2026-12-05T12:00:00Z', 'late')

    status, out, err = run_stats('--reports', @dir, '--since', '2026-12-05')
    expect(status).to eq(0), err
    expect(out).to start_with("rails_tia stats: 2026-12-05T00:00:00Z – 2026-12-05T12:00:00Z (2 reports read)\n\n")
    expect(out).to include("- executed spec_ratio: p50 25.0%, p90 25.0%, mean 25.0% (1 run)\n")

    status, out, err = run_stats('--reports', @dir, '--format', 'json', '--until', '2026-12-05T00:00:00+00:00')
    expect(status).to eq(0), err
    data = JSON.parse(out)
    expect(data).to include('schema_version' => 1, 'report_count' => 2, 'until' => '2026-12-05T00:00:00Z')
    expect(data.fetch('select').first).to include('run_count' => 1)
  end

  it 'warns about skipped files and still summarizes the rest' do
    write_selection('2026-12-05T12:00:00Z', 'valid')
    File.write(File.join(@dir, 'audit-broken.json'), 'not json')

    status, out, err = run_stats('--reports', @dir)

    expect(status).to eq(0)
    expect(out).to start_with('rails_tia stats: 2026-12-05T12:00:00Z – 2026-12-05T12:00:00Z (1 report read, 1 skipped)')
    expect(err).to include("[rails_tia] Skipped #{File.join(@dir, 'audit-broken.json')}: invalid JSON")
  end

  it 'fails without output when the reports cannot be read as requested' do
    [
      [[], 'Required option: --reports'],
      [['--reports', File.join(@dir, 'missing')], 'Report directory not found'],
      [['--reports', @dir, '--since', '2026-12-05T00:00:00'], 'Invalid --since'],
      [['--reports', @dir, '--until', 'tomorrow'], 'Invalid --until'],
      [['--reports', @dir, File.join(@dir, 'second')], 'Unexpected arguments'],
    ].each do |arguments, message|
      status, out, err = run_stats(*arguments)
      expect(status).to eq(1)
      expect(out).to eq('')
      expect(err).to include(message)
    end
  end
end
