# frozen_string_literal: true

# Unit tests for main.rb.
# Run with: ruby test/test_main.rb

require 'coverage'
Coverage.start(lines: true)

require 'rspec/autorun'
require 'open3'
require 'stringio'
require 'tmpdir'
require 'rbconfig'

MAIN_RB = File.expand_path('../main.rb', __dir__)
require MAIN_RB

# Prints one line per example, grouped by describe/context, plus a summary.
class ReadableFormatter
  RSpec::Core::Formatters.register self, :example_group_started, :example_group_finished,
                                   :example_passed, :example_failed, :example_pending,
                                   :dump_failures, :dump_summary

  def initialize(output)
    @output = output
    @depth = 0
  end

  def example_group_started(notification)
    @output.puts if @depth.zero?
    @output.puts "#{indent}#{notification.group.description}"
    @depth += 1
  end

  def example_group_finished(_notification)
    @depth -= 1
  end

  def example_passed(notification)
    @output.puts "#{indent}[PASS] #{notification.example.description}"
  end

  def example_failed(notification)
    @output.puts "#{indent}[FAIL] #{notification.example.description}"
  end

  def example_pending(notification)
    @output.puts "#{indent}[SKIP] #{notification.example.description}"
  end

  def dump_failures(notification)
    return if notification.failed_examples.empty?

    @output.puts "\nFailures:"
    notification.failed_examples.each_with_index do |example, index|
      @output.puts "\n  #{index + 1}) #{example.full_description}"
      @output.puts "     #{example.exception.class}: #{example.exception.message}".gsub("\n", "\n     ")
      location = example.exception.backtrace&.find { |l| l.include?(__dir__) || l.include?(MAIN_RB) }
      @output.puts "     # #{location}" if location
    end
  end

  def dump_summary(summary)
    @output.puts "\n#{summary.example_count} examples, #{summary.failure_count} failures, " \
                 "#{summary.pending_count} pending (#{summary.formatted_duration})"
  end

  private

  def indent
    '  ' * @depth
  end
end

RSpec.configure do |config|
  config.formatter = ReadableFormatter
  config.color = false
end

FakeStatus = Struct.new(:ok) do
  def success?
    ok
  end
end

# Replaces Open3.popen3 so no real command is executed.
# Returns an array that collects every command passed to popen3.
def stub_popen3(stdout: "", stderr: "", success: true)
  commands = []
  allow(Open3).to receive(:popen3) do |command, &block|
    commands << command
    wait_thr = double('wait_thr', value: FakeStatus.new(success))
    block.call(StringIO.new, StringIO.new(stdout), StringIO.new(stderr), wait_thr)
  end
  commands
end

RSpec.describe 'main.rb' do
  around do |example|
    saved_env = ENV.to_h
    saved_status = $exit_status_code
    example.run
  ensure
    ENV.replace(saved_env)
    $exit_status_code = saved_status
  end

  describe '#get_env_variable' do
    it 'returns the value when the variable is set' do
      ENV['AC_TEST_KEY'] = 'value'
      expect(get_env_variable('AC_TEST_KEY')).to eq('value')
    end

    it 'returns nil when the variable is missing' do
      ENV.delete('AC_TEST_KEY')
      expect(get_env_variable('AC_TEST_KEY')).to be_nil
    end

    it 'returns nil when the variable is empty' do
      ENV['AC_TEST_KEY'] = ''
      expect(get_env_variable('AC_TEST_KEY')).to be_nil
    end
  end

  describe '#capitalize_first_char' do
    it 'capitalizes only the first character' do
      expect(capitalize_first_char(+'debugStaging')).to eq('DebugStaging')
    end

    it 'leaves an already capitalized string unchanged' do
      expect(capitalize_first_char(+'Release')).to eq('Release')
    end

    it 'handles a single character' do
      expect(capitalize_first_char(+'a')).to eq('A')
    end

    it 'raises ArgumentError with context for an empty string' do
      expect { capitalize_first_char(+'') }
        .to raise_error(ArgumentError, /capitalize_first_char: expected a non-empty variant name/)
    end

    it 'raises ArgumentError with context for nil' do
      expect { capitalize_first_char(nil) }
        .to raise_error(ArgumentError, /capitalize_first_char: expected a non-empty variant name, got nil/)
    end
  end

  describe '#run_command' do
    it 'passes the composed command to Open3 and prints it' do
      commands = stub_popen3(stdout: "line1\nline2\n")
      expect { run_command('cd /project && chmod +x ./gradlew && ./gradlew :app:lintDebug', false) }
        .to output("@@[command] cd /project && chmod +x ./gradlew && ./gradlew :app:lintDebug\nline1\nline2\n").to_stdout
      expect(commands).to eq(['cd /project && chmod +x ./gradlew && ./gradlew :app:lintDebug'])
    end

    it 'keeps the exit status code at 0 on success' do
      stub_popen3
      $exit_status_code = 0
      expect { run_command('true', false) }.to output.to_stdout
      expect($exit_status_code).to eq(0)
    end

    it 'exits when the command fails and skip_abort is false' do
      stub_popen3(stderr: 'boom', success: false)
      expect do
        expect { run_command('./gradlew :app:lintDebug', false) }.to raise_error(SystemExit) { |e| expect(e.success?).to be(false) }
      end.to output(/boom/).to_stdout
    end

    it 'does not exit but sets the exit status code when skip_abort is true' do
      stub_popen3(stderr: 'lint failed', success: false)
      $exit_status_code = 0
      expect { run_command('./gradlew :app:lintDebug', true) }.to output(/lint failed/).to_stdout
      expect($exit_status_code).to eq(-1)
    end

    it 'passes an empty command through unchanged' do
      commands = stub_popen3
      expect { run_command('', false) }.to output("@@[command] \n").to_stdout
      expect(commands).to eq([''])
    end
  end

  describe 'required environment variables' do
    let(:tmpdir) { Dir.mktmpdir }
    after { FileUtils.rm_rf(tmpdir) }

    # All required variables are valid; the variable under test is overridden.
    # Validation runs before any gradle or copy step, so a missing variable
    # aborts without touching the toolchain.
    let(:base_env) do
      {
        'AC_VARIANTS' => 'debug',
        'AC_REPOSITORY_DIR' => tmpdir,
        'AC_TEMP_DIR' => tmpdir,
        'AC_PROJECT_PATH' => nil,
        'AC_MODULE' => 'app',
        'AC_OUTPUT_DIR' => File.join(tmpdir, 'output')
      }
    end

    def run_main(env)
      Open3.capture3(env, "#{RbConfig.ruby} #{MAIN_RB}")
    end

    {
      'AC_OUTPUT_DIR' => 'Missing output folder.'
    }.each do |key, message|
      it "aborts when #{key} is missing" do
        _stdout, stderr, status = run_main(base_env.merge(key => nil))
        expect(status.success?).to be(false)
        expect(stderr).to include(message)
      end

      it "aborts when #{key} is empty" do
        _stdout, stderr, status = run_main(base_env.merge(key => ''))
        expect(status.success?).to be(false)
        expect(stderr).to include(message)
      end
    end
  end
end

# Print the coverage report after all examples have run.
RSpec.configure do |config|
  config.after(:suite) do
    lines = Coverage.result.fetch(MAIN_RB, {})[:lines] || []
    relevant = lines.compact
    covered = relevant.count(&:positive?)
    percent = relevant.empty? ? 0.0 : (covered * 100.0 / relevant.size)
    puts "\nCoverage report"
    puts format('  main.rb: %<covered>d / %<total>d lines (%<percent>.1f%%)',
                covered: covered, total: relevant.size, percent: percent)
    puts '  (top-level script body is exercised via subprocess and is not counted here)'
  end
end
