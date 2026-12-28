require 'rails_tia/cli'

RSpec.describe 'doctor' do
  around do |example|
    with_project(['spec/a_spec.rb', '.rails_tia.yml']) do |root|
      @root = root
      @config = RailsTia::Configuration.load(root: root)
      example.run
    end
  end

  before { allow(RailsTia::Ci).to receive(:build).and_return(RailsTia::Ci::Git.new(@config)) }

  def doctor
    original = $stdout
    $stdout = StringIO.new
    status = RailsTia::Cli.start(['doctor', '--root', @root])
    [status, $stdout.string]
  ensure
    $stdout = original
  end

  it 'exits with status zero when all checks pass' do
    RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['lib/a.rb']).dump(@config.map_path)

    status, output = doctor
    expect(status).to eq(0)
    expect(output).to include('RailsTia::Ci::Git (MR: true)')
    expect(output).not_to include('not in the map')
  end

  it 'recognizes mapped specs when the glob starts with ./' do
    File.write(File.join(@root, '.rails_tia.yml'), "spec_glob: ./spec/**/*_spec.rb\n")
    RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['lib/a.rb']).dump(@config.map_path)

    status, output = doctor
    expect(status).to eq(0)
    expect(output).not_to include('not in the map')
  end

  it 'names discovered specs missing from the map without failing' do
    specs = (1..7).map { |i| "spec/missing_#{i}_spec.rb" }
    specs.each { |spec| File.write(File.join(@root, spec), '') }
    RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['lib/a.rb']).dump(@config.map_path)

    status, output = doctor
    expect(status).to eq(0)
    expect(output).to match(%r{^ok\s+Coverage map\s+1 specs / 1 sources / generated \S+ / 7 discovered specs not in the map: })
    expect(output).to include("#{specs.first(5).join(', ')} and 2 more")
  end

  it 'marks a stale map before naming missing specs and names none for an empty map' do
    File.write(File.join(@root, 'spec/b_spec.rb'), '')
    RailsTia::Map.new(generated_at: Time.now - (30 * 86_400)).add('spec/a_spec.rb', ['lib/a.rb']).dump(@config.map_path)

    status, output = doctor
    expect(status).to eq(1)
    expect(output).to match(%r{^NG\s+Coverage map\s+.* \(stale\) / 1 discovered specs not in the map: spec/b_spec\.rb$})

    RailsTia::Map.new(generated_at: Time.now).dump(@config.map_path)
    expect(doctor.last).not_to include('not in the map')
  end

  it 'fails for an incomplete map and only mentions failed specs in a complete one' do
    map = RailsTia::Map.new(generated_at: Time.now).add('spec/a_spec.rb', ['lib/a.rb']).mark_failed(['spec/a_spec.rb'])
    map.dump(@config.map_path)
    status, output = doctor
    expect(status).to eq(0)
    expect(output).to match(%r{^ok\s+Coverage map\s+1 specs / 1 sources / 1 specs failed / generated })

    map.mark_incomplete!.dump(@config.map_path)
    status, output = doctor
    expect(status).to eq(1)
    expect(output).to match(%r{^NG\s+Coverage map\s+.* / incomplete / generated })
  end

  it 'reports a corrupt map and continues with the remaining checks' do
    FileUtils.mkdir_p(File.dirname(@config.map_path))
    File.write(@config.map_path, 'broken JSON')

    status, output = doctor
    expect(status).to eq(1)
    expect(output).to match(/^NG\s+Coverage map\s+Invalid map file/)
    expect(output).to include('CI adapter', 'Static mappings')
  end
end
